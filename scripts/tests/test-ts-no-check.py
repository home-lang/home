#!/usr/bin/env python3
"""noCheck differential lifecycle controls for installed TS 5.7.3/native 7.0.2.

Run sequentially under the repository memory guard. No downloads. Captures exact
streams, exits, authored/output bytes, timestamps and versioned build-info. The
separate watch runner exercises configuration publication and process restarts.
"""
from pathlib import Path
import argparse, copy, hashlib, importlib.util, json, re, shutil, subprocess
spec = importlib.util.spec_from_file_location('overrides', Path(__file__).with_name('test-ts-build-overrides.py'))
o = importlib.util.module_from_spec(spec); spec.loader.exec_module(o)
c = o.c
BAD = 'export const x: number = "bad";\n'
GOOD = 'export const x: number = 1;\n'
SYNTAX = 'export const x: number = ;\n'

def summarize(directory):
    result = o.summarize(directory)
    for name, record in result.items():
        info = json.loads((directory/name).read_text()); info = info.get('program', info)
        record['check_pending'] = bool(info.get('checkPending'))
        if record.get('schema') == 'nonincremental': continue
        record['semantic_pending'] = []
        for entry in info.get('semanticDiagnosticsPerFile', []):
            if not isinstance(entry,int):continue
            path=((directory/name).parent/info['fileNames'][entry-1]).resolve()
            if path.is_relative_to(directory) and path.is_file():record['semantic_pending'].append(str(path.relative_to(directory)))
        record['semantic_pending'].sort()
        record['emit_diagnostics'] = []
        for entry in info.get('emitDiagnosticsPerFile', []):
            if not isinstance(entry, list): continue
            path = (directory/name).parent/info['fileNames'][entry[0]-1]
            for d in entry[1]:
                start = d.get('start', d.get('pos'))
                record['emit_diagnostics'].append([str(path.resolve().relative_to(directory)),d['code'],start,d.get('length',d.get('end',0)-(start or 0))])
    return result

def main():
    p=argparse.ArgumentParser(description=__doc__)
    for k in ('home','classic','native','output'):p.add_argument('--'+k,type=Path,required=True)
    p.add_argument('--case',action='append');a=p.parse_args()
    root=a.output.resolve();root.mkdir(parents=True,exist_ok=False);shutil.copyfile(__file__,root/'runner.py')
    engines={k:getattr(a,k).resolve() for k in ('home','classic','native')}
    report={'passed':False,'observations':[],'failures':[],'compilers':{},'version_differences':[
        'Home follows native exits and noCheck build-info transitions; classic syntax pending state and plain-build record format differ.',
        'SDK diagnostic serialization, virtual/builtin library inventories and hash algorithms are versioned; raw bytes are captured. Logical semantic-pending comparisons include fixture-owned files, not native builtin-library pseudo paths.',
        'Ordinary nonincremental invocations emit again; incremental checked errors can reuse retained diagnostic state.',
        'Imported consumer JS source-map segment parity remains separate; reference fixtures omit maps.',
        'Home retains only established declaration signatures; SDKs also cache provisional type shapes during noEmit and JavaScript-only rebuilds.',
        'Home conservatively retains an unchecked-file marker on warm syntax failures. Native relies on errors/checkPending instead; classic retains the marker except in the observed noEmit path. Syntax errors must still be re-reported by Home/native.',
        'Classic 5.7.3 ordinary noEmit exits 2 on fresh errors and 1 on repeated errors, and its build noCheck cache omits a repeated syntax error; native 7.0.2 continues reporting it.']}
    def check(ok,label):
        if not ok:report['failures'].append(label)
    for k,exe in engines.items():
        r=subprocess.run([str(exe),'--version'],capture_output=True,text=True,timeout=15);assert r.returncode==0 and not r.stderr
        if k!='home':assert r.stdout.strip()==('Version 5.7.3' if k=='classic' else 'Version 7.0.2')
        report['compilers'][k]={'path':str(exe),'sha256':c.digest(exe),'version':r.stdout}
    report['compilers']['classic']['implementation_sha256']=c.digest(engines['classic'].parent.parent/'lib/_tsc.js')
    cases=[]
    for kind in ('composite','incremental','plain','js-only','noemit'):
        for mode in ('project','build','direct'):
            if mode=='direct' and kind!='plain':continue
            phases=[('initial',BAD,[]),('current',None,[]),('check',None,['--noCheck','false']),('check-current',None,['--noCheck','false']),('nocheck',None,['--noCheck','true']),('syntax',SYNTAX,[]),('syntax-current',None,[]),('semantic',BAD,[]),('recover',GOOD,['--noCheck','false']),('recover-current',None,['--noCheck','false']),('last-wins',None,['--noCheck','true','--noCheck','false'])]
            if mode=='build':phases.insert(2,('dry-check',None,['--noCheck','false','--dry']))
            if mode=='build':phases += [('dry',None,['--noCheck','true','--dry']),('force',None,['--noCheck','true','--force']),('clean',None,['--noCheck','true','--clean']),('rebuild',None,['--noCheck'])]
            cases.append((kind+'-'+mode,kind,mode,phases))
    for kind in ('retained','retained-noemit','retained-independent','references','multi-roots','relaxed'):
        phases=[('check',BAD,['--noCheck','false']),('nocheck',None,['--noCheck','true']),('nocheck-current',None,['--noCheck']),('check-again',None,['--noCheck','false']),('recover',GOOD,['--noCheck','false']),('unchecked',None,['--noCheck']),('checked',None,['--noCheck','false'])]
        if kind in ('references','multi-roots'):phases += [('dry-check',None,['--noCheck','false','--dry']),('force',None,['--noCheck','true','--force']),('dry-clean',None,['--noCheck','true','--clean','--dry']),('clean',None,['--noCheck','true','--clean']),('rebuild',None,['--noCheck','true'])]
        cases.append((kind,kind,'build',phases))
    diagnostics={'duplicate':'export const x: number = 1;\nexport const x: number = 2;\n','duplicate-global':'const x: number = 1;\nconst x: number = 2;\n','missing-import':'import { missing } from "absent-package";\nexport const x = missing;\n','grammar':'export const x: number;\n','unused-expect':'// @ts-expect-error\nexport const x: number = 1;\n','inference':'export function value() { return 1; }\n','isolated-annotated':GOOD,'isolated-emit':'export const x = 1 + 2;\n','isolated-noemit':'export const x = 1 + 2;\n','config':GOOD,'missing-root':GOOD}
    for kind,src in diagnostics.items():cases.append((kind,kind,'build',[('initial',src,['--declaration','false'] if kind=='config' else []),('current',None,['--declaration','false'] if kind=='config' else [])]+([('check',None,['--noCheck','false']),('nocheck',None,['--noCheck','true'])] if kind in ('isolated-emit','isolated-noemit') else [])))
    for case,kind,mode,phases in cases:
        if a.case and case not in a.case:continue
        for engine,exe in engines.items():
            d=root/case/engine;d.mkdir(parents=True)
            def put(name,value):
                path=d/name;path.parent.mkdir(parents=True,exist_ok=True);path.write_text(value if isinstance(value,str) else json.dumps(value,indent=2)+'\n')
            projects=['lib','app','spare'] if kind in ('references','multi-roots') else ['lib']
            co={'strict':True,'target':'ESNext','module':'ESNext','noEmitOnError':True,'noCheck':True,'outDir':'dist','declaration':True,'sourceMap':True,'declarationMap':True}
            if kind!='plain':co['incremental' if kind=='incremental' else 'composite']=True
            if kind=='js-only':co.pop('composite');co['incremental']=True;co['declaration']=False;co['declarationMap']=False
            if 'noemit' in kind:co['noEmit']=True
            if kind=='relaxed':co['noEmitOnError']=False
            if kind.startswith('isolated'):co['isolatedDeclarations']=True
            if kind=='config':co['declaration']=False
            if kind in ('grammar','missing-import','inference'):co['sourceMap']=False;co['declarationMap']=False
            if kind=='missing-import':co.pop('composite');co['incremental']=True;co['declaration']=False
            if kind=='duplicate-global':co['emitDeclarationOnly']=True
            if kind=='unused-expect':co['removeComments']=True
            if kind in ('references','multi-roots'):co['sourceMap']=False;co['declarationMap']=False
            base=dict(co);base.pop('outDir');put('base.json',{'compilerOptions':base})
            for project in projects:
                cfg={'extends':'../base.json','compilerOptions':{'outDir':'dist'},'files':['index.ts']+(['missing.ts'] if kind=='missing-root' else [])}
                if kind=='config':cfg['compilerOptions']['declaration']=False
                if kind=='retained-independent':cfg['files'].append('other.ts');put(project+'/other.ts','export const other: number = 1;\n')
                if project=='app':cfg['references']=[{'path':'../lib'}]
                put(project+'/tsconfig.json',cfg)
                put(project+'/index.ts', 'import { x } from "../lib/index";\nexport const result: number = x;\n' if project=='app' else GOOD)
                put(project+'/dist/unrelated.js','// another tool owns this\n')
            put('tsconfig.json',{'files':[],'references':[{'path':'./app'},{'path':'./spare'}] if len(projects)>1 else [{'path':'./lib'}]})
            records={};old_payloads={}
            for phase,source,flags in phases:
                if source is not None:put('lib/index.ts',source)
                if kind=='retained-independent' and phase=='nocheck':put('lib/other.ts','export const other: number = 2;\n')
                targets=['app','spare'] if kind=='multi-roots' else ['tsconfig.json']
                command=[str(exe),'--build',*targets,'--pretty','false',*flags] if mode=='build' else [str(exe),'--project',str(d/'lib/tsconfig.json'),'--pretty','false',*flags]
                if mode=='direct':command=[str(exe),*(['--ignoreConfig'] if engine!='classic' else []),'lib/index.ts','--strict','--target','ESNext','--module','ESNext','--noEmitOnError','--declaration','--sourceMap','--declarationMap','--outDir','lib/dist','--noCheck','true','--pretty','false',*flags]
                before=c.snapshot(d);r=subprocess.run(command,cwd=d,capture_output=True,text=True,timeout=30);after=c.snapshot(d)
                capture=root/'captures'/case/engine/phase;shutil.copytree(d,capture)
                label=f'{case}/{engine}/{phase}'
                check(not r.stderr,label+': stderr')
                for name,value in before.items():
                    if name.endswith(('.json','/unrelated.js')) or (name.endswith('.ts') and not name.endswith('.d.ts')):check(value==after.get(name),label+': authored/unrelated '+name)
                if '--dry' in flags:check(before==after,label+': dry no writes')
                row={'case':case,'kind':kind,'mode':mode,'engine':engine,'phase':phase,'command':command,'cwd':str(d),'stdout':r.stdout,'stderr':r.stderr,'exit':r.returncode,'before':before,'after':after,'capture':str(capture.relative_to(root)), 'changed':sorted(n for n in set(before)|set(after) if before.get(n)!=after.get(n)), 'normalized_stdout':o.CLOCK.sub('',r.stdout).replace(str(d),'<ROOT>'),'build_info':summarize(d),'raw_root_records':o.validate_records(d,records,engine,check,label)}
                payloads={}
                for name in row['build_info']:
                    info=json.loads((d/name).read_text());info=info.get('program',info)
                    check('noCheck' not in info.get('options',{}),label+': noCheck does not invalidate saved diagnostic identity')
                    if engine in ('home','native') and phase in ('syntax','syntax-current'):check(info.get('errors') is True,label+': syntax cannot become a checked success')
                    payloads[name]=[value for value in info.get('semanticDiagnosticsPerFile',[]) if isinstance(value,list)]
                row['raw_semantic_payloads']=payloads
                if kind.startswith('retained') and phase in ('nocheck','nocheck-current','check-again'):
                    check(payloads==old_payloads,label+': entire retained diagnostic payload')
                old_payloads=payloads
                report['observations'].append(row);c.save(capture/'run.json',row);c.save(root/'report.json',report);print(label,'captured',flush=True)
    indexed={(r['case'],r['engine'],r['phase']):r for r in report['observations']}
    for row in report['observations']:
        if row['engine']=='native':continue
        case,engine,phase=row['case'],row['engine'],row['phase'];native=indexed[case,'native',phase];label=f'{case}/{engine}/{phase}'
        expected_stream=native['normalized_stdout']
        if engine=='classic' and ((case=='noemit-build' and phase=='syntax-current') or (case=='isolated-noemit' and phase in ('current','nocheck'))):expected_stream=''
        check(row['normalized_stdout']==expected_stream,label+': complete stream')
        expected_exit=native['exit']
        if engine=='classic' and row['mode']=='build' and expected_exit and any(n.endswith('.tsbuildinfo') and n.startswith(('app/','spare/')) for n in row['changed']):expected_exit=2
        if engine=='classic' and case=='noemit-project' and phase in ('check','syntax'):expected_exit=2
        if engine=='classic' and ((case=='noemit-build' and phase=='syntax-current') or (case=='isolated-noemit' and phase in ('current','nocheck'))):expected_exit=0
        if engine=='classic' and case=='relaxed' and phase in ('check','check-again'):expected_exit=1
        check(row['exit']==expected_exit,label+': versioned exit')
        outputs=lambda r:{n:v['sha256'] for n,v in r['after'].items() if n.endswith(('.js','.d.ts','.map'))}
        check(outputs(row)==outputs(native),label+': exact emitted bytes/file set')
        check(row['changed']==native['changed'],label+': output/build-info timestamp selection')
        expected_info=copy.deepcopy(native['build_info'])
        for name,info in expected_info.items():
            if engine=='classic' and phase in ('syntax','syntax-current') and case.startswith(('composite-','incremental-','js-only-')):info['pending']=['lib/index.ts'];info['semantic_pending']=['lib/index.ts']
            if engine=='home' and phase in ('syntax','syntax-current'):info['semantic_pending']=['lib/index.ts']
            # SDK signatures here are provisional shapes, not established d.ts output.
            # Home deliberately records only hashes of declarations actually on disk.
            if engine=='home' and (row['kind'] in ('noemit','retained-noemit','js-only') or row['kind']=='missing-import'):
                info['signature_present']={root_name:False for root_name in info['signature_present']}
        if row['kind']!='plain':check(row['build_info']==expected_info,label+': versioned build-info state')
        else:check({name:info['check_pending'] for name,info in row['build_info'].items()}=={name:info['check_pending'] for name,info in native['build_info'].items()},label+': plain-build pending validation')
    report['passed']=not report['failures'];c.save(root/'report.json',report)
    print(json.dumps({'passed':report['passed'],'observations':len(report['observations']),'failures':report['failures']},indent=2));raise SystemExit(0 if report['passed'] else 1)
if __name__=='__main__':main()
