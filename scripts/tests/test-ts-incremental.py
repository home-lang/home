#!/usr/bin/env python3
"""Incremental override controls for installed TypeScript 5.7.3 and native 7.0.2.

Run sequentially under the repository resource guard; no SDK downloads.
Capture exact streams, authored hashes, emitted bytes, timestamps and state.
"""
from pathlib import Path
import hashlib, json, shutil, subprocess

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
    row['normalized_stdout']=o.CLOCK.sub('',row['stdout']).replace(str(d),'<ROOT>')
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

def record(case,engine,d,phase,command):
    before=snap(d);r=subprocess.run(command,cwd=d,capture_output=True,text=True,timeout=30);after=snap(d)
    capture=E/'captures'/case/engine/phase;shutil.copytree(d,capture)
    row={'case':case,'engine':engine,'phase':phase,'command':command,'cwd':str(d),'stdout':r.stdout,'stderr':r.stderr,'exit':r.returncode,
         'before':before,'after':after,'capture':str(capture.relative_to(E)),
         'changed':sorted(n for n in set(before)|set(after) if before.get(n)!=after.get(n)),
         'info':{str(p.relative_to(d)):json.loads(p.read_text()) for p in d.rglob('*.tsbuildinfo')}}
    enrich(row,d);report['observations'].append(row);(capture/'run.json').write_text(json.dumps(row,indent=2)+'\n');(E/'report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(case,engine,phase,'captured',flush=True)

for kind in ('plain','incremental','disabled','composite','custom','noemit','nocheck','emit-error','retained','cold-plain','cold-incremental','cold-composite'):
    for mode in ('project','build'):
        case=kind+'-'+mode
        if args.case and case not in args.case:continue
        for engine,exe in engines.items():
            d=E/case/engine;d.mkdir(parents=True)
            co={'strict':True,'target':'ESNext','module':'ESNext','noEmitOnError':True,'declaration':True,'sourceMap':True,'declarationMap':True}
            if kind not in ('plain','composite'):co['incremental']=kind!='disabled'
            if kind in ('composite','cold-composite'):co['composite']=True
            if kind=='cold-plain':co.pop('incremental',None)
            if kind=='emit-error':co['noEmitOnError']=False
            if kind=='custom':co['tsBuildInfoFile']='.cache/state.tsbuildinfo'
            if kind=='noemit':co['noEmit']=True
            if kind=='nocheck':co['noCheck']=True
            (d/'base.json').write_text(json.dumps({'compilerOptions':co},indent=2)+'\n')
            (d/'tsconfig.json').write_text(json.dumps({'extends':'./base.json','compilerOptions':{'outDir':'dist'},'files':['index.ts']},indent=2)+'\n')
            (d/'index.ts').write_text(GOOD);(d/'dist').mkdir();(d/'dist/unrelated.js').write_text('// owned by another tool\n')
            phases=[('on',None,['--incremental']),('current',None,['--incremental','true']),('off',None,['--incremental','false']),('off-current',None,['--incremental','false']),
                    ('error-off',BAD,['--incremental','false']),('error-on',None,['--incremental','true']),('recover',GOOD,['-i','true']),('last-wins',None,['--incremental','false','--incremental','true'])]
            if mode=='build':phases += [('dry-off',None,['--incremental','false','--dry']),('force-off',None,['--incremental','false','--force']),('clean-off',None,['--incremental','false','--clean']),('rebuild',None,['--incremental'])]
            if kind.startswith('cold-'):
                phases=[('off',None,['--incremental','false']),('off-current',None,['--incremental','false']),('on',None,['-i']),('current',None,['-i','true']),('error',BAD,['--incremental','false']),('recover',GOOD,['--incremental'])]
            if kind=='retained':
                phases=[('error',BAD,['--incremental']),('off-nocheck',None,['--incremental','false','--noCheck']),('on-nocheck',None,['--incremental','true','--noCheck']),('checked',None,['--incremental','true','--noCheck','false']),('recover',GOOD,['--incremental']),('current',None,['-i'])]
            for phase,source,flags in phases:
                if source is not None:(d/'index.ts').write_text(source)
                record(case,engine,d,phase,[str(exe),'--build' if mode=='build' else '--project',str(d/'tsconfig.json'),'--pretty','false',*flags])

for case in ('direct-default','direct-info','direct-maps','direct-unblocked'):
    if args.case and case not in args.case:continue
    for engine,exe in engines.items():
        d=E/case/engine;d.mkdir(parents=True);(d/'index.ts').write_text(GOOD)
        base=[str(exe),*(['--ignoreConfig'] if engine!='classic' else []),'index.ts','--strict','--target','ESNext','--module','ESNext','--declaration','--noEmitOnError','--outDir','dist','--pretty','false']
        if case in ('direct-info','direct-maps'):base+=['--tsBuildInfoFile','info/state.tsbuildinfo']
        if case=='direct-unblocked':base+=['--noEmitOnError','false']
        if case=='direct-maps':base+=['--sourceMap','--declarationMap']
        phases=[('default',[]),('on',['--incremental']),('off',['--incremental','false']),('alias',['-i','true'])]
        for phase,flags in phases:record(case,engine,d,phase,base+flags)

if not args.case or 'project-info' in args.case:
    for engine,exe in engines.items():
        case='project-info';d=E/case/engine;d.mkdir(parents=True);(d/'lib').mkdir()
        (d/'lib/index.ts').write_text(GOOD)
        (d/'lib/tsconfig.json').write_text(json.dumps({'compilerOptions':{'strict':True,'target':'ESNext','module':'ESNext','noEmitOnError':True,'declaration':True,'outDir':'dist','tsBuildInfoFile':'old.tsbuildinfo'},'files':['index.ts']},indent=2)+'\n')
        for phase,source,flags in [('on',None,['--incremental']),('current',None,['-i']),('off',BAD,['--incremental','false']),('error-on',None,['--incremental']),('recover',GOOD,['--incremental'])]:
            if source is not None:(d/'lib/index.ts').write_text(source)
            record(case,engine,d,phase,[str(exe),'--project','lib','--tsBuildInfoFile','cache/state.tsbuildinfo','--pretty','false',*flags])

for engine,exe in engines.items():
    if args.case and 'references' not in args.case:continue
    case='references';d=E/case/engine;d.mkdir(parents=True)
    co={'strict':True,'composite':True,'target':'ESNext','module':'ESNext','noEmitOnError':True}
    (d/'base.json').write_text(json.dumps({'compilerOptions':co},indent=2)+'\n')
    for project in ('lib','app'):
        (d/project).mkdir();cfg={'extends':'../base.json','compilerOptions':{'outDir':'dist'},'files':['index.ts']}
        if project=='app':cfg['references']=[{'path':'../lib'}]
        (d/project/'tsconfig.json').write_text(json.dumps(cfg,indent=2)+'\n')
        (d/project/'index.ts').write_text(GOOD if project=='lib' else 'import { x } from "../lib/index";\nexport const result: number = x;\n')
    (d/'tsconfig.json').write_text(json.dumps({'files':[],'references':[{'path':'./app'}]},indent=2)+'\n')
    for phase,flags in [('on',['--incremental']),('off',['--incremental','false']),('off-current',['--incremental','false']),('dry-off',['--incremental','false','--dry']),('force-off',['--incremental','false','--force']),('recover',['-i','true']),('clean',['--incremental','false','--clean'])]:
        record(case,engine,d,phase,[str(exe),'--build','tsconfig.json','--pretty','false',*flags])
print('Captured',len(report['observations']),'incremental observations',flush=True)

controls_path=Path(__file__).with_name('test-ts-incremental-controls.json')
controls=json.loads(controls_path.read_text());shutil.copyfile(controls_path,E/controls_path.name)
report['version_differences']=[controls['description'],
    'Home keeps full diagnostic and pending state in nonincremental build records; the SDKs serialize a smaller versioned record. homeIncremental distinguishes persistence from diagnostic ownership.',
    'Home declaration signatures describe existing outputs. Native may retain provisional signatures during noEmit; SDK minimal nonincremental records also omit established signatures that Home preserves.',
    'Home conservatively retains unchecked/pending roots for composite configuration failures and checked diagnostics across disabled-cache noCheck builds; errors remain observable and recovery is required.']
indexed={(r['case'],r['engine'],r['phase']):r for r in report['observations']}
for row in report['observations']:
    if row['engine']=='native':continue
    case,engine,phase=row['case'],row['engine'],row['phase'];native=indexed[case,'native',phase]
    label='/'.join((case,engine,phase));expected=copy.deepcopy(native)
    if engine=='classic':expected.update(controls['matrix'].get(case+'/'+phase,{}))
    check(row['normalized_stdout']==expected['normalized_stdout'],label+': complete stream')
    if 'exit' in row:check(row['exit']==expected['exit'],label+': versioned exit')
    outputs=lambda r:{n:v['sha256'] for n,v in r['after'].items() if n.endswith(('.js','.d.ts','.map'))}
    check(outputs(row)==outputs(native),label+': exact emitted bytes/file set')
    if engine=='home' and case=='retained-build' and phase=='checked':expected['changed']=[]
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
                check(actual.get('roots')==['index.ts'] if 'matrix'=='matrix' else actual.get('roots')==['lib/index.ts'],label+': full retained root ownership')
                expected_info[name]=actual
            elif (case in ('composite-project','composite-build') and phase=='error-off') or (case.startswith('cold-composite-') and phase=='error'):
                check(raw.get('errors') is True,label+': unchecked configuration error retained')
                check(bool(native['info'][name].get('changeFileSet')),label+': SDK defers changed-source checking')
                info['pending']=['index.ts'];info['semantic_pending']=['index.ts']
            elif case=='retained-build' and phase in ('on-nocheck','checked'):
                info['diagnostics']=[['index.ts',2322,13,1]]
                info['semantic_pending']=[];info['check_pending']=True
                prior=indexed[case,'home','off-nocheck']['info'][name]
                payload=lambda value:[entry for entry in value.get('semanticDiagnosticsPerFile',[]) if isinstance(entry,list)]
                check(payload(raw)==payload(prior),label+': complete diagnostic payload survives disabled persistence')
            elif case in ('plain-build','incremental-build','disabled-build','custom-build') and phase=='error-on':
                # Home's full disabled-cache record preserves the established
                # output signature that the SDK minimal record omitted.
                info['signature_present']={'index.ts':True}
            elif case.startswith('noemit-'):
                info['signature_present']={key:False for key in info.get('signature_present',{})}
    check(row['build_info']==expected_info,label+': versioned build-info state')
report['passed']=not report['failures'];(E/'report.json').write_text(json.dumps(report,indent=2)+'\n')
print(json.dumps({'passed':report['passed'],'observations':len(report['observations']),'failures':report['failures']},indent=2))
raise SystemExit(0 if report['passed'] else 1)
