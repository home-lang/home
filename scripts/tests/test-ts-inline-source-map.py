#!/usr/bin/env python3
"""Installed SDK controls for inline source maps; run under the memory guard.

No downloads. Capture raw streams, complete files and timestamps. The reference
fixture contains classic/native differences only, never Home-derived results.
Reference projects use independent exports; imported-consumer JS mapping
segments remain a separately scoped preexisting compatibility gap.
"""
from pathlib import Path
import argparse, base64, copy, hashlib, importlib.util, json, re, selectors, shutil, subprocess


def module(name, filename):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(filename))
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


nc = module('no_check', 'test-ts-no-check.py')
w = module('config_watch', 'test-ts-config-watch.py')
GOOD = 'export const x: number = 1;\n'
BAD = 'export const x: number = "bad";\n'
ON = ['--inlineSourceMap', '--sourceMap', 'false']
OFF = ['--inlineSourceMap', 'false', '--sourceMap', 'false']
EXTERNAL = ['--inlineSourceMap', 'false', '--sourceMap']
CONFLICT = ['--inlineSourceMap', '--sourceMap']
CONTROLS = Path(__file__).with_name('test-ts-inline-source-map-controls.json')


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def snapshot(directory):
    return {str(p.relative_to(directory)): {'sha256': digest(p), 'mtime_ns': p.stat().st_mtime_ns}
            for p in sorted(directory.rglob('*')) if p.is_file()}


def watch_cycle(phase):
    error = phase in ('error','external')
    diagnostic = "lib/index.ts(1,14): error TS2322: Type 'string' is not assignable to type 'number'.\n" if error else ''
    body = diagnostic + ('Found 1 error.' if error else 'Found 0 errors.') + ' Watching for file changes.\n'
    change = 'File change detected. Starting incremental compilation...\n'
    prefix = 'Starting compilation in watch mode...\n' if phase=='initial' or phase.startswith('restart-') else change
    return prefix+body, change+body


def map_options(info):
    return {name:{k:v for k,v in value.get('options',{}).items()
                  if k in ('sourceMap','inlineSourceMap','inlineSources','declarationMap')}
            for name,value in info.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('home', 'classic', 'native', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--controls-only', action='store_true')
    parser.add_argument('--watch', action='store_true')
    parser.add_argument('--case', action='append')
    args = parser.parse_args()
    root = args.output.resolve(); root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(__file__, root/'runner.py')
    engines = {k: getattr(args, k).resolve() for k in ('classic', 'native') if args.controls_only}
    if not args.controls_only:
        engines = {k: getattr(args, k).resolve() for k in ('home', 'classic', 'native')}
    report = {'passed': False, 'compilers': {}, 'observations': [], 'failures': [],
              'version_differences': [
                  'Home follows native diagnostics/exits; classic differences are pinned from installed SDK controls.',
                  'Home retains full state in nonincremental build records, with homeIncremental=false; SDK minimal records omit options and per-file state.',
                  'Home retains only established declaration signatures; native may keep provisional signatures under noEmit.',
                  'Active project watch and solution watch preserve byte-identical outputs. Each retained file must match its prior timestamp and SDK bytes.',
                  'Watch clocks/blank lines and up to two complete duplicate SDK cycles are normalized; raw streams remain captured.']}

    def check(ok, label):
        if not ok: report['failures'].append(label)

    for engine, exe in engines.items():
        run = subprocess.run([str(exe), '--version'], capture_output=True, text=True, timeout=15)
        assert run.returncode == 0 and not run.stderr
        if engine != 'home': assert run.stdout.strip() == 'Version ' + {'classic':'5.7.3', 'native':'7.0.2'}[engine]
        report['compilers'][engine] = {'path': str(exe), 'sha256': digest(exe), 'version': run.stdout}
    report['compilers']['classic']['implementation_sha256'] = digest(engines['classic'].parent.parent/'lib/_tsc.js')

    def record(case, engine, phase, directory, command, before, authored, run):
        after = snapshot(directory); capture = root/'captures'/case/engine/phase
        shutil.copytree(directory, capture)
        label = '/'.join((case, engine, phase))
        row = {'case':case, 'engine':engine, 'phase':phase, 'command':command, 'cwd':str(directory),
               'before':before, 'authored_before':authored, 'after':after, **run,
               'capture':str(capture.relative_to(root)), 'changed':sorted(n for n in set(before)|set(after) if before.get(n)!=after.get(n)),
               'info':{str(p.relative_to(directory)):json.loads(p.read_text()) for p in directory.rglob('*.tsbuildinfo')},
               'build_info':nc.summarize(directory), 'embedded_maps':{}}
        check(not row['stderr'], label+': stderr')
        if args.watch:
            check(row.get('exit') is None and not row.get('timeout'), label+': live complete cycle')
            row['normalized_stdout'] = nc.c.watch_payload(row['stdout']).replace(str(directory), '<ROOT>')
            cycle, repeat = watch_cycle(phase)
            check(row['normalized_stdout'] in [cycle+repeat*i for i in range(1 if engine=='home' else 3)], label+': exact complete watch cycles')
            row['normalized_stdout'] = cycle
        else:
            row['normalized_stdout'] = nc.o.CLOCK.sub('', row['stdout']).replace(str(directory), '<ROOT>')
        for name, value in authored.items():
            if name.endswith('.json') or name.endswith('unrelated.js') or (name.endswith('.ts') and not name.endswith('.d.ts')):
                check(after.get(name)==value, label+': authored/untouched '+name)
        if '--dry' in command: check(before==after, label+': dry writes')
        for p in directory.rglob('*.js'):
            prefix = '//# sourceMappingURL=data:application/json;base64,'
            if prefix not in p.read_text(): continue
            body, encoded = p.read_text().rsplit(prefix, 1)
            decoded = base64.b64decode(encoded, validate=True)
            sm = json.loads(decoded)
            check(sm['version']==3 and sm['file']==p.name and bool(sm['mappings']), label+': real V3 mappings')
            check(body.endswith('\n'), label+': mapping comment separator')
            for i, source in enumerate(sm['sources']):
                src = (p.parent/source).resolve()
                check(src.is_relative_to(directory) and src.exists(), label+': source path')
                if 'sourcesContent' in sm and str(p.relative_to(directory)) in row['changed']:
                    check(sm['sourcesContent'][i]==src.read_text(), label+': embedded source text')
            row['embedded_maps'][str(p.relative_to(directory))] = sm
        for name, info in row['info'].items():
            check(info['version']=={'home':'5.6.0', 'classic':'5.7.3', 'native':'7.0.2'}[engine], label+': versioned state')
            roots = row['build_info'].get(name,{}).get('roots',[])
            own_error = any(source+'(' in row['stdout'] for source in roots)
            config = str(Path(name).parent.parent/'tsconfig.json')
            own_error = own_error or config+'(' in row['stdout'] or (len(row['info'])==1 and 'error TS' in row['stdout'])
            if engine=='home' and name in row['changed'] and own_error:
                check(info.get('errors') or any(isinstance(x,list) for x in info.get('semanticDiagnosticsPerFile',[])) or info.get('emitDiagnosticsPerFile'), label+': retained error')
        row['map_options'] = map_options(row['info'])
        report['observations'].append(row)
        (capture/'run.json').write_text(json.dumps(row, indent=2)+'\n')
        (root/'report.json').write_text(json.dumps(report, indent=2)+'\n')
        print(label+' captured', flush=True)

    if args.watch:
        cases = [(mode+'-'+flag, mode, flag) for mode in ('project','build') for flag in ('config','on','off')]
    else:
        cases = [(kind+'-'+mode, mode, kind) for kind in ('plain','incremental','composite') for mode in ('project','build')]
        cases += [('sources-project','project','sources'), ('references-build','build','references'),
                  ('noemit-project','project','noemit'), ('nocheck-build','build','nocheck'),
                  ('local-project','project','local'), ('relaxed-project','project','relaxed'),
                  ('direct','direct','direct'), ('direct-plain','direct','plain')]
    for case, mode, kind in cases:
        if args.case and case not in args.case: continue
        for engine, exe in engines.items():
            directory = root/case/engine; directory.mkdir(parents=True)
            def put(name, value):
                path = directory/name; path.parent.mkdir(parents=True, exist_ok=True)
                w.publish(path, value if isinstance(value,str) else json.dumps(value,indent=2)+'\n')
            co = {'strict':True, 'target':'ESNext', 'module':'ESNext', 'noEmitOnError':True,
                  'inlineSourceMap':False, 'declaration':True, 'declarationMap':True}
            if kind != 'plain': co['incremental'] = True
            if kind in ('composite','references') or (args.watch and mode=='build'): co['composite'] = True
            if kind=='sources': co.update(inlineSources=True, sourceMap=True)
            if kind=='noemit': co['noEmit'] = True
            if kind=='nocheck': co['noCheck'] = True
            if kind=='relaxed': co['noEmitOnError'] = False
            projects = ['lib','app'] if kind=='references' else ['lib']
            if mode!='direct':
                put('base.json', {'compilerOptions':co})
                for project in projects:
                    cfg = {'extends':'../base.json', 'compilerOptions':{'outDir':'dist'}, 'files':['index.ts']}
                    if kind=='local': cfg['compilerOptions'].update(inlineSourceMap=False, sourceMap=False)
                    if project=='app': cfg['references']=[{'path':'../lib'}]
                    put(project+'/tsconfig.json', cfg)
                    put(project+'/index.ts', GOOD)
                put('tsconfig.json', {'files':[], 'references':[{'path':'./'+projects[-1]}]})
            else: put('index.ts', GOOD)
            put('lib/dist/unrelated.js','// another tool owns this\n')
            command = [str(exe)]
            if mode=='direct':
                command += ['index.ts','--target','ESNext','--module','ESNext','--strict','--noEmitOnError','--declaration','--declarationMap','--outDir','dist']
                # Native 7 searches parent configs even with positional files.
                # Classic 5 already ignores project configs in this mode.
                if engine!='classic': command += ['--ignoreConfig']
                if kind!='plain': command += ['--incremental','--tsBuildInfoFile','state.tsbuildinfo']
            else: command += ['--build' if mode=='build' else '--project','tsconfig.json' if mode=='build' else 'lib']
            command += ['--pretty','false']
            if args.watch:
                selected = [] if kind=='config' else (ON if kind=='on' else OFF)
                process = selector = None
                def stop():
                    if process is None: return
                    process.terminate()
                    try: process.wait(timeout=5)
                    except subprocess.TimeoutExpired: process.kill(); process.wait()
                    selector.close(); process.stdout.close(); process.stderr.close()
                try:
                    for phase in ('initial','inline','error','external','recover','disabled','restart-on','restart-off'):
                        before = snapshot(directory)
                        if phase in ('inline','external','disabled'):
                            co['inlineSourceMap'] = phase=='inline'; co['sourceMap'] = phase=='external'
                            put('base.json', {'compilerOptions':co})
                        if phase in ('error','recover'): put('lib/index.ts', BAD if phase=='error' else GOOD)
                        if phase.startswith('restart-'):
                            stop(); process = None; selected = ON if phase=='restart-on' else OFF
                        authored = snapshot(directory)
                        if process is None:
                            cmd = command+['--watch','--preserveWatchOutput',*selected]
                            process = subprocess.Popen(cmd,cwd=directory,stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=0,start_new_session=True)
                            selector = selectors.DefaultSelector()
                            selector.register(process.stdout,selectors.EVENT_READ,'stdout'); selector.register(process.stderr,selectors.EVENT_READ,'stderr')
                        record(case,engine,phase,directory,cmd,before,authored,w.wait(process,selector))
                finally: stop()
            else:
                stages = [('initial',[]),('inline',ON),('current',['--inlineSourceMap','true','--sourceMap','false']),
                          ('off',OFF),('external',EXTERNAL),('inline-again',ON),('conflict',CONFLICT),('recover-options',ON),
                          ('error',ON),('retained',ON),('recover',ON),('last-wins',OFF+ON),
                          ('declarations',ON+['--emitDeclarationOnly']),('return-js',ON+['--emitDeclarationOnly','false'])]
                if kind=='sources': stages=[(phase, EXTERNAL if phase=='off' else flags) for phase,flags in stages]
                if mode=='build': stages += [('dry',OFF+['--dry']),('force',ON+['--force']),('clean-dry',ON+['--clean','--dry']),('clean',ON+['--clean']),('rebuild',ON)]
                for phase, flags in stages:
                    if phase in ('error','recover'): put('index.ts' if mode=='direct' else 'lib/index.ts', BAD if phase=='error' else GOOD)
                    before = snapshot(directory); cmd=command+flags
                    run = subprocess.run(cmd,cwd=directory,capture_output=True,text=True,timeout=30)
                    record(case,engine,phase,directory,cmd,before,before,{'stdout':run.stdout,'stderr':run.stderr,'exit':run.returncode})

    indexed = {(r['case'],r['engine'],r['phase']):r for r in report['observations']}
    comparable = ('normalized_stdout','exit','changed','build_info','map_options')
    differences = {}
    for row in report['observations']:
        if row['engine']!='classic': continue
        native = indexed[row['case'],'native',row['phase']]
        diff = {key:row.get(key) for key in comparable if row.get(key)!=native.get(key)}
        if diff: differences[row['case']+'/'+row['phase']] = diff
    if args.controls_only:
        (root/'reference-differences.json').write_text(json.dumps(differences,indent=2)+'\n')
    else:
        controls=json.loads(CONTROLS.read_text()); shutil.copyfile(CONTROLS,root/CONTROLS.name)
        expected_differences=controls['watch' if args.watch else 'matrix']
        for key,value in differences.items(): check(value==expected_differences.get(key),key+': pinned SDK difference')
        for row in report['observations']:
            if row['engine']=='native': continue
            case,engine,phase=(row[k] for k in ('case','engine','phase')); label='/'.join((case,engine,phase))
            native=indexed[case,'native',phase]; expected=copy.deepcopy(native)
            if engine=='classic': expected.update(expected_differences.get(case+'/'+phase,{}))
            for key in ('normalized_stdout','exit'): check(row.get(key)==expected.get(key),label+': '+key)
            outputs=lambda r:{n:m['sha256'] for n,m in r['after'].items() if n.endswith(('.js','.d.ts','.map'))}
            check(outputs(row)==outputs(native),label+': exact output bytes/file set')
            check(row['embedded_maps']==native['embedded_maps'],label+': decoded embedded maps')
            if engine=='home' and args.watch and (case.startswith('build-') or (phase!='initial' and not phase.startswith('restart-'))):
                retained = [n for n in expected['changed'] if n.endswith(('.js','.d.ts','.map')) and n in row['before']
                            and row['before'][n]==row['after'].get(n) and n in native['before']
                            and native['before'][n]['sha256']==native['after'].get(n,{}).get('sha256')]
                row['retained_identical_outputs'] = retained
                expected['changed'] = [n for n in expected['changed'] if n not in retained]
            check(row['changed']==expected['changed'],label+': changed files/timestamps')
            if engine=='home':
                for name,info in expected['build_info'].items():
                    if info.get('schema')=='nonincremental':
                        actual = row['build_info'].get(name,{})
                        check(row['info'].get(name,{}).get('homeIncremental') is False,label+': nonincremental cache ownership')
                        check(actual.get('roots')==['lib/index.ts'] and actual.get('check_pending')==info.get('check_pending'),label+': retained roots/validation')
                        expected['build_info'][name] = actual
                        # SDK minimal records have no serialized options.
                        expected['map_options'][name] = row['map_options'].get(name,{})
                    elif case=='noemit-project':
                        info['signature_present']={key:False for key in info.get('signature_present',{})}
            check(row['build_info']==expected['build_info'],label+': versioned state')
            check(row['map_options']==expected['map_options'],label+': serialized map options')
    report['passed']=not report['failures']
    (root/'report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps({'passed':report['passed'],'observations':len(report['observations']),'failures':report['failures']},indent=2))
    raise SystemExit(0 if report['passed'] else 1)


if __name__=='__main__': main()
