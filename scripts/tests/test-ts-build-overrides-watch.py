#!/usr/bin/env python3
"""Watch/restart controls for build emit overrides; installed SDKs only.

Run sequentially under the repository memory guard. Preserve raw streams and
normalize only clock decorations and repeated complete native watch cycles.
"""
from pathlib import Path
import argparse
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


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(file))
    value = importlib.util.module_from_spec(spec); spec.loader.exec_module(value); return value


b = module('overrides', 'test-ts-build-overrides.py'); c = b.c
w = module('configuration_watch', 'test-ts-config-watch.py')
CASES = {
    'noemit-on': ({'noEmit': False}, ['--noEmit', 'true'], ['--noEmit', 'false']),
    'reference-noemit': ({'noEmit': False}, ['--noEmit', 'true'], ['--noEmit', 'false']),
    'noemit-off': ({'noEmit': True}, ['--noEmit', 'false'], ['--noEmit', 'true']),
    'maps-off': ({'sourceMap': True, 'declarationMap': True}, ['--sourceMap', 'false', '--declarationMap', 'false'], ['--sourceMap', 'true', '--declarationMap', 'true']),
    'declaration-off': ({'declaration': True}, ['--declaration', 'false'], ['--declaration', 'true']),
    'declaration-only': ({'emitDeclarationOnly': False}, ['--emitDeclarationOnly', 'true'], ['--emitDeclarationOnly', 'false']),
    'declaration-only-off': ({'emitDeclarationOnly': True}, ['--emitDeclarationOnly', 'false'], ['--emitDeclarationOnly', 'true']),
    'reference-import': ({'emitDeclarationOnly': False}, ['--emitDeclarationOnly', 'true'], ['--emitDeclarationOnly', 'false']),
}
PHASES = ('initial', 'implementation', 'base-flip', 'error', 'base-restore', 'recover', 'restart', 'after-restart')
START = 'Starting compilation in watch mode...\n'; CHANGE = 'File change detected. Starting incremental compilation...\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('home', 'classic', 'native', 'output'): parser.add_argument('--'+name, type=Path, required=True)
    parser.add_argument('--case', action='append', choices=CASES)
    args = parser.parse_args(); root = args.output.resolve(); root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(__file__, root/'runner.py')
    engines = {name:getattr(args,name).resolve() for name in ('home','classic','native')}
    report = {'passed':False,'observations':[],'failures':[],'compilers':{},'version_differences':['SDK noEmit checks cache provisional declaration shapes while emit signatures remain missing; Home retains only established output signatures. Exact presence and pending state are checked separately.', 'SDKs rewrite unchanged maps and nonincremental JS/declarations in the specified active rebuild cases; Home preserves identical bytes and timestamps. Suppressed and unrelated artifacts must remain untouched in every engine.', 'Classic omits pending consumer emit on TS6310; native retains pending roots. Classic leaves build-info untouched for noEmit base-flip and nonincremental errored base-restore; native refreshes those records.']}
    def check(ok,label):
        if not ok: report['failures'].append(label)
    for name,exe in engines.items():
        p=_run_process_group([str(exe),'--version'],capture_output=True,text=True,timeout=15)
        assert p.returncode==0 and not p.stderr
        if name!='home':assert p.stdout.strip()==('Version 5.7.3' if name=='classic' else 'Version 7.0.2')
        report['compilers'][name]={'path':str(exe),'sha256':c.digest(exe),'version':p.stdout}
    report['compilers']['classic']['implementation_sha256']=c.digest(engines['classic'].parent.parent/'lib/_tsc.js')
    for case in args.case or CASES:
        base_flags,flags,restart_flags=CASES[case]
        for engine,exe in engines.items():
            d=root/case/engine;d.mkdir(parents=True)
            def put(name,value):
                path=d/name;path.parent.mkdir(parents=True,exist_ok=True);w.publish(path,value if isinstance(value,str) else json.dumps(value,indent=2)+'\n')
            co={'strict':True,'target':'ESNext','module':'ESNext','noEmitOnError':True,**base_flags}
            if case!='declaration-off':co['composite']=True
            base={'compilerOptions':co};put('base.json',base)
            projects=['lib','app','spare'] if case in ('declaration-only','reference-import','reference-noemit') else ['lib']
            for project in projects:
                cfg={'extends':'../base.json','compilerOptions':{'outDir':'dist'},'files':['index.ts']}
                if project=='app':cfg['references']=[{'path':'../lib'}]
                put(project+'/tsconfig.json',cfg)
                source='import { value } from "../lib/index";\nexport const result: number = value;\n' if project=='app' and case in ('reference-import','reference-noemit') else 'export const value: number = 1;\n'
                put(project+'/index.ts',source)
            put('tsconfig.json',{'files':[],'references':[{'path':'./app'},{'path':'./spare'}] if len(projects)>1 else [{'path':'./lib'}]})
            put('lib/dist/unrelated.js','// another tool owns this\n')
            process=None;selector=None;command=[];records={}
            def stop():
                if process is None:return
                process.terminate()
                try:process.wait(timeout=5)
                except subprocess.TimeoutExpired:process.kill();process.wait()
                selector.close();process.stdout.close();process.stderr.close()
            try:
                for phase in PHASES:
                    # Capture output ownership before notifying any watcher.
                    before=c.snapshot(d)
                    if phase=='implementation':put('lib/index.ts','export const value: number = 2;\n')
                    if phase=='error':put('lib/index.ts','export const value: number = "bad";\n')
                    if phase in ('recover','after-restart'):put('lib/index.ts',f'export const value: number = {3 if phase=="recover" else 4};\n')
                    if phase in ('base-flip','base-restore'):
                        for key,value in base_flags.items():co[key]=not value if phase=='base-flip' else value
                        put('base.json',base)
                    if phase=='restart':stop();process=None
                    authored_before=c.snapshot(d)
                    if process is None:
                        selected=restart_flags if phase=='restart' else flags
                        command=[str(exe),'--build','tsconfig.json','--watch','--pretty','false','--preserveWatchOutput',*selected]
                        process=subprocess.Popen(command,cwd=d,stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=0,start_new_session=True)
                        selector=selectors.DefaultSelector();selector.register(process.stdout,selectors.EVENT_READ,'stdout');selector.register(process.stderr,selectors.EVENT_READ,'stderr')
                    run=w.wait(process,selector);after=c.snapshot(d);capture=root/'captures'/case/engine/phase;capture.mkdir(parents=True)
                    for name in after:
                        dest=capture/name;dest.parent.mkdir(parents=True,exist_ok=True);shutil.copyfile(d/name,dest)
                    row={'case':case,'engine':engine,'phase':phase,'command':command,'cwd':str(d),'before':before,'authored_before':authored_before,'after':after,'capture':str(capture.relative_to(root)),**run}
                    label=f'{case}/{engine}/{phase}'
                    check(process.poll() is None and run.get('exit') is None,label+': watch lifetime');check(not run['stderr'],label+': stderr');check(not run.get('timeout'),label+': complete watch cycle')
                    for name,value in authored_before.items():
                        if name.endswith(('/index.ts','.json','/unrelated.js')):check(after.get(name)==value,label+': authored/unrelated '+name)
                    diag="lib/index.ts(1,14): error TS2322: Type 'string' is not assignable to type 'number'.\n" if phase in ('error','base-restore') else ''
                    if case=='reference-noemit' and phase not in ('restart','after-restart'):
                        diag+=f"app/tsconfig.json(10,5): error TS6310: Referenced project '{d}/lib' may not disable emit.\n"
                    error_count=diag.count('error TS')
                    body=diag+f'Found {error_count} error{"" if error_count==1 else "s"}. Watching for file changes.\n'
                    expected=(START if phase in ('initial','restart') else CHANGE)+body
                    payload=c.watch_payload(run['stdout']);allowed=[expected] if engine=='home' else [expected+(CHANGE+body)*i for i in range(3)]
                    check(payload in allowed,label+': complete versioned watch stream')
                    row['normalized_stdout']=payload;row['build_info']=b.summarize(d)
                    row['raw_root_records']=b.validate_records(d,records,engine,check,label)
                    row['changed']=sorted(n for n in set(before)|set(after) if n.endswith(('.js','.d.ts','.map','.tsbuildinfo')) and before.get(n)!=after.get(n))
                    # Error suppression protects every existing library artifact.
                    if diag:
                        for name,value in before.items():
                            if name.startswith('lib/') and name.endswith(('.js','.d.ts','.map')):check(after.get(name)==value,label+': suppressed timestamp '+name)
                    c.save(capture/'run.json',row);report['observations'].append(row);c.save(root/'report.json',report);print(label,'checked',flush=True)
            finally:stop()
    indexed={(r['case'],r['engine'],r['phase']):r for r in report['observations']}
    for row in report['observations']:
        if row['engine']=='native':continue
        native=indexed[row['case'],'native',row['phase']];label=f"{row['case']}/{row['engine']}/{row['phase']}"
        outputs=lambda r:{n:v['sha256'] for n,v in r['after'].items() if n.endswith(('.js','.d.ts','.map'))}
        check(outputs(row)==outputs(native),label+': exact output bytes and file set')
        expected_changes=native['changed']
        if row['engine']=='home' and row['case']=='maps-off' and row['phase']=='after-restart':
            retained=['lib/dist/index.js.map','lib/dist/index.d.ts.map']
            for name in retained:
                check(row['before'][name]==row['after'][name],label+': identical map timestamp '+name)
                check(native['before'][name]['sha256']==native['after'][name]['sha256'],label+': SDK unchanged map bytes '+name)
            expected_changes=[name for name in expected_changes if name not in retained]
        if row['engine']=='home' and row['case']=='declaration-off' and row['phase'] in ('base-flip','restart','after-restart'):
            name='lib/dist/index.d.ts' if row['phase']=='after-restart' else 'lib/dist/index.js'
            check(row['before'][name]==row['after'][name],label+': identical emitted timestamp '+name)
            check(native['before'][name]['sha256']==native['after'][name]['sha256'],label+': SDK unchanged emitted bytes '+name)
            expected_changes=[n for n in expected_changes if n!=name]
        if row['engine']=='classic' and (row['case'],row['phase']) in (('noemit-on','base-flip'),('declaration-off','base-restore')):expected_changes=[]
        if row['engine']=='classic' and row['case']=='reference-noemit' and row['phase'] in ('base-flip','base-restore'):expected_changes=[]
        check(row['changed']==expected_changes,label+': versioned timestamp selection')
        expected_info=copy.deepcopy(native['build_info'])
        if row['case']=='noemit-on' and row['phase'] in ('implementation','base-flip','error','base-restore','recover'):
            native_info=native['build_info']['lib/dist/tsconfig.tsbuildinfo']
            check(native_info['signature_present']=={'lib/index.ts':True},label+': SDK provisional signature')
            check(native_info['pending']==native_info['missing_emit_signatures']==['lib/index.ts'],label+': SDK unestablished emit')
            if row['engine']=='home':expected_info['lib/dist/tsconfig.tsbuildinfo']['signature_present']={'lib/index.ts':False}
        if row['case']=='reference-noemit' and row['phase'] not in ('restart','after-restart'):
            lib=native['build_info']['lib/dist/tsconfig.tsbuildinfo']
            check(lib['signature_present']=={'lib/index.ts':row['phase']!='initial'},label+': native provisional library signature')
            check(lib['pending']==lib['missing_emit_signatures']==['lib/index.ts'],label+': native library pending emit')
            check(native['build_info']['spare/dist/tsconfig.tsbuildinfo']['signature_present']=={'spare/index.ts':False},label+': untouched sibling signature')
            if row['engine']=='home':expected_info['lib/dist/tsconfig.tsbuildinfo']['signature_present']={'lib/index.ts':False}
            if row['engine']=='classic':
                expected_info['app/dist/tsconfig.tsbuildinfo']['pending']=[]
                expected_info['app/dist/tsconfig.tsbuildinfo']['missing_emit_signatures']=[]
        if row['case']!='declaration-off':check(row['build_info']==expected_info,label+': logical versioned build-info state')
    report['passed']=not report['failures'];c.save(root/'report.json',report)
    print(json.dumps({'passed':report['passed'],'observations':len(report['observations']),'failures':report['failures']},indent=2))
    raise SystemExit(0 if report['passed'] else 1)


if __name__=='__main__':main()
