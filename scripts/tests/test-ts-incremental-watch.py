#!/usr/bin/env python3
"""Incremental override controls for installed TypeScript 5.7.3 and native 7.0.2.

Run sequentially under the repository resource guard; no SDK downloads.
Capture exact streams, authored hashes, emitted bytes, timestamps and state.
"""
from pathlib import Path
import importlib.util, json, selectors, shutil, subprocess, hashlib

spec=importlib.util.spec_from_file_location('watch',Path(__file__).with_name('test-ts-config-watch.py'))
w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
import argparse, importlib.util, copy, re
p=argparse.ArgumentParser(description='Installed TypeScript incremental override differential controls; run sequentially under the repository resource guard.')
for key in ('home','classic','native','output'):p.add_argument('--'+key,type=Path,required=True)
p.add_argument('--case',action='append');args=p.parse_args()
E=args.output.resolve();E.mkdir(parents=True,exist_ok=False)
shutil.copyfile(__file__,E/'runner.py')
engines={key:getattr(args,key).resolve() for key in ('home','classic','native')}
spec=importlib.util.spec_from_file_location('nc',Path(__file__).with_name('test-ts-no-check.py'))
nc=importlib.util.module_from_spec(spec);spec.loader.exec_module(nc)
o=nc.o
GOOD='export const x: number = 1;\n';BAD='export const x: number = "bad";\n'
def digest(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def snap(d):return {str(p.relative_to(d)):{'sha256':digest(p),'mtime_ns':p.stat().st_mtime_ns} for p in sorted(d.rglob('*')) if p.is_file()}
report={'passed':False,'compilers':{},'observations':[],'failures':[]}
def check(ok,label):
    if not ok:report['failures'].append(label)

def enrich(row,d):
    label='/'.join(row[k] for k in ('case','engine','phase'))
    check(not row['stderr'],label+': stderr')
    for name,value in row.get('authored_before',row['before']).items():
        if name.endswith('.json') or name.endswith('unrelated.js') or (name.endswith('.ts') and not name.endswith('.d.ts')):
            check(value==row['after'].get(name),label+': authored/untouched '+name)
    if '--dry' in row['command']:check(row['before']==row['after'],label+': dry no writes')
    row['normalized_stdout']=nc.c.watch_payload(row['stdout']).replace(str(d),'<ROOT>')
    check(row.get('exit') is None and not row.get('timeout'),label+': live complete watch cycle')
    case,phase,engine=row['case'],row['phase'],row['engine']
    config_error=case=='build-composite' and phase in ('initial','base-off','recover')
    source_error=phase in ('error','base-off') and case!='build-nocheck' and (not config_error or engine=='classic')
    diag="lib/index.ts(1,14): error TS2322: Type 'string' is not assignable to type 'number'.\n" if source_error else ''
    if config_error:diag+='lib/tsconfig.json(3,3): error TS6379: Composite projects may not disable incremental compilation.\n'
    count=diag.count('error TS');body=diag+f'Found {count} error{"" if count==1 else "s"}. Watching for file changes.\n'
    change='File change detected. Starting incremental compilation...\n'
    expected=('Starting compilation in watch mode...\n' if phase=='initial' or phase.startswith('restart-') else change)+body
    check(row['normalized_stdout'] in [expected+(change+body)*i for i in range(1 if engine=='home' else 3)],label+': exact complete watch cycles')
    row['normalized_stdout']=expected
    row['build_info']=nc.summarize(d)
    row['raw_root_records']={}
    for name,info in row['info'].items():
        if 'fileInfos' not in info:continue
        roots=[]
        for value in info.get('root',[]):roots.extend(range(value[0],value[1]+1) if isinstance(value,list) else [value])
        for index in roots:
            source=((d/name).parent/info['fileNames'][index-1]).resolve()
            if not source.is_relative_to(d):continue
            check(source.exists(),label+': build-info root resolves to authored source')
            if not source.exists():continue
            values=info['fileInfos'];record=values[index-1] if isinstance(values,list) else values[str(index-1)]
            if isinstance(record,str):record={'version':record}
            row['raw_root_records'][name+':'+str(source.relative_to(d))]=record
            check(bool(record.get('version')),label+': root source version')
            # A disabled cache may deliberately retain an older source version.
            if row['engine']=='home' and name in row['changed']:
                check(record.get('version')==hashlib.sha1(source.read_bytes()).hexdigest(),label+': emitted root SHA1')
            if row['engine']=='home' and record.get('signature'):
                declaration=source.parent/'dist'/(source.stem+'.d.ts')
                check(declaration.exists() and record['signature']==hashlib.sha1(declaration.read_bytes()).hexdigest(),label+': established declaration signature')
    for name,info in row['info'].items():
        check('incremental' not in info.get('options',{}),label+': incremental absent from serialized options')
        check(info.get('version')=={'home':'5.6.0','classic':'5.7.3','native':'7.0.2'}[row['engine']],label+': versioned state')
        if row['engine']=='home' and name in row['changed'] and 'error TS' in row['stdout']:
            diagnostics=[entry for entry in info.get('semanticDiagnosticsPerFile',[]) if isinstance(entry,list)]
            check(bool(info.get('errors') or diagnostics or info.get('emitDiagnosticsPerFile')),label+': error cannot become checked success')

for engine,exe in engines.items():
    r=subprocess.run([str(exe),'--version'],capture_output=True,text=True,timeout=15);assert r.returncode==0 and not r.stderr
    if engine!='home':assert r.stdout.strip()==('Version 5.7.3' if engine=='classic' else 'Version 7.0.2')
    report['compilers'][engine]={'path':str(exe),'sha256':digest(exe),'version':r.stdout}
report['compilers']['classic']['implementation_sha256']=digest(engines['classic'].parent.parent/'lib/_tsc.js')
cases=[(mode+'-'+flag,mode,flag) for mode in ('project','build') for flag in ('config','on','off')]+[('build-composite','build','config'),('build-nocheck','build','config')]
for case,mode,flag in cases:
    if args.case and case not in args.case:continue
    for engine,exe in engines.items():
        d=E/case/engine;d.mkdir(parents=True);(d/'lib').mkdir()
        def put(name,value):w.publish(d/name,value if isinstance(value,str) else json.dumps(value,indent=2)+'\n')
        co={'strict':True,'target':'ESNext','module':'ESNext','incremental':False,'noEmitOnError':True,'declaration':True,'sourceMap':True,'declarationMap':True}
        if case=='build-composite':co['composite']=True
        if case=='build-nocheck':co['noCheck']=True
        put('base.json',{'compilerOptions':co});put('lib/tsconfig.json',{'extends':'../base.json','compilerOptions':{'outDir':'dist'},'files':['index.ts']})
        put('lib/index.ts',GOOD);put('tsconfig.json',{'files':[],'references':[{'path':'./lib'}]})
        selected=[] if flag=='config' else ['--incremental','true' if flag=='on' else 'false']
        process=None;selector=None
        def stop():
            if process is None:return
            process.terminate()
            try:process.wait(timeout=5)
            except subprocess.TimeoutExpired:process.kill();process.wait()
            selector.close();process.stdout.close();process.stderr.close()
        try:
            for phase in ('initial','base-on','error','base-off','recover','restart-on','restart-off'):
                before=snap(d)
                if phase.startswith('base-'):co['incremental']=phase=='base-on';put('base.json',{'compilerOptions':co})
                if phase in ('error','recover'):put('lib/index.ts',BAD if phase=='error' else GOOD)
                if phase.startswith('restart-'):stop();process=None;selected=['--incremental','true' if phase=='restart-on' else 'false']
                authored=snap(d)
                if process is None:
                    cmd=[str(exe),'--build' if mode=='build' else '--project','tsconfig.json' if mode=='build' else str(d/'lib/tsconfig.json'),'--watch','--pretty','false','--preserveWatchOutput',*selected]
                    process=subprocess.Popen(cmd,cwd=d,stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=0,start_new_session=True)
                    selector=selectors.DefaultSelector();selector.register(process.stdout,selectors.EVENT_READ,'stdout');selector.register(process.stderr,selectors.EVENT_READ,'stderr')
                run=w.wait(process,selector);after=snap(d);capture=E/'captures'/case/engine/phase;shutil.copytree(d,capture)
                row={'case':case,'engine':engine,'phase':phase,'command':cmd,'cwd':str(d),'before':before,'authored_before':authored,'after':after,'capture':str(capture.relative_to(E)),**run,
                     'changed':sorted(n for n in set(before)|set(after) if before.get(n)!=after.get(n)),
                     'info':{str(p.relative_to(d)):json.loads(p.read_text()) for p in d.rglob('*.tsbuildinfo')}}
                enrich(row,d);report['observations'].append(row);(capture/'run.json').write_text(json.dumps(row,indent=2)+'\n');(E/'report.json').write_text(json.dumps(report,indent=2)+'\n');print(case,engine,phase,'captured',flush=True)
        finally:stop()
print('Captured',len(report['observations']),'incremental watch observations',flush=True)

controls_path=Path(__file__).with_name('test-ts-incremental-controls.json')
controls=json.loads(controls_path.read_text());shutil.copyfile(controls_path,E/controls_path.name)
report['version_differences']=[controls['description'],
    'Home keeps full diagnostic and pending state in nonincremental build records; the SDKs serialize a smaller versioned record. homeIncremental distinguishes persistence from diagnostic ownership.',
    'Home declaration signatures describe existing outputs. Native may retain provisional signatures during noEmit.',
    'Home preserves byte-identical outputs during active project watch rebuilds and solution watch builds, including solution restarts. Every retained file is checked against both prior timestamps and exact SDK bytes; build-info acknowledgement is compared separately.',
    'Home conservatively retains unchecked/pending roots for composite configuration failures and checked diagnostics across disabled-cache noCheck builds; errors remain observable and recovery is required.']
indexed={(r['case'],r['engine'],r['phase']):r for r in report['observations']}
for row in report['observations']:
    if row['engine']=='native':continue
    case,engine,phase=row['case'],row['engine'],row['phase'];native=indexed[case,'native',phase]
    label='/'.join((case,engine,phase));expected=copy.deepcopy(native)
    if engine=='classic':expected.update(controls['watch'].get(case+'/'+phase,{}))
    check(row['normalized_stdout']==expected['normalized_stdout'],label+': complete stream')
    if 'exit' in row:check(row['exit']==expected['exit'],label+': versioned exit')
    outputs=lambda r:{n:v['sha256'] for n,v in r['after'].items() if n.endswith(('.js','.d.ts','.map'))}
    check(outputs(row)==outputs(native),label+': exact emitted bytes/file set')
    if engine=='home' and (case.startswith('build-') or (phase!='initial' and not phase.startswith('restart-'))):
        retained=[]
        for name in expected['changed']:
            if not name.endswith(('.js','.d.ts','.map')) or name not in row['before']:continue
            if row['before'][name]==row['after'].get(name) and name in native['before'] and native['before'][name]['sha256']==native['after'].get(name,{}).get('sha256'):
                retained.append(name)
        row['retained_identical_outputs']=retained
        expected['changed']=[name for name in expected['changed'] if name not in retained]
    check(row['changed']==expected['changed'],label+': output/build-info timestamp selection')
    expected_info=copy.deepcopy(expected['build_info'])
    if engine=='home':
        check(set(row['build_info'])==set(native['build_info']),label+': build-info file ownership')
        for name,info in list(expected_info.items()):
            actual=row['build_info'].get(name,{})
            raw=row['info'].get(name,{})
            if info.get('schema')=='nonincremental':
                # SDK minimal records do not expose per-file diagnostic state.
                # Home must keep the full state, mark persistence disabled and
                # still agree about pending validation and the authored roots.
                check(raw.get('homeIncremental') is False,label+': disabled per-file cache')
                check(actual.get('check_pending')==info.get('check_pending'),label+': nonincremental validation pending')
                check(actual.get('roots')==['index.ts'] if 'watch'=='matrix' else actual.get('roots')==['lib/index.ts'],label+': full retained root ownership')
                expected_info[name]=actual
            elif case=='build-composite' and phase=='recover':
                check(raw.get('errors') is True,label+': unchecked configuration error retained')
                info['semantic_pending']=['lib/index.ts']
            elif case.startswith('noemit-'):
                info['signature_present']={key:False for key in info.get('signature_present',{})}
    check(row['build_info']==expected_info,label+': versioned build-info state')
report['passed']=not report['failures'];(E/'report.json').write_text(json.dumps(report,indent=2)+'\n')
print(json.dumps({'passed':report['passed'],'observations':len(report['observations']),'failures':report['failures']},indent=2))
raise SystemExit(0 if report['passed'] else 1)
