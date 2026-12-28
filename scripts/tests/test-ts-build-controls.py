#!/usr/bin/env python3
"""Installed SDK controls for ordinary --build dry/clean/force/verbose behavior.

No downloads. Run sequentially under the repository memory admission guard.
The only actual-stream normalizations are clock prefixes and fixture root paths.
Classic-version expectations are rendered separately; compiler output is retained.
Maps on the library are compared byte-for-byte. Import source-map segment parity
is separate (an existing Goal 6 discrepancy), so consumers do not enable JS maps.
"""
from pathlib import Path
import argparse
import copy
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group

sp=importlib.util.spec_from_file_location('solution_build',Path(__file__).with_name('test-ts-solution-build.py'))
s=importlib.util.module_from_spec(sp);sp.loader.exec_module(s)
c=s.c
CASES=('normal','stop','chain','chain-stop','inherited','noemit','emit-errors','multi-roots','configuration','declaration-only','js-input')
CLOCK=re.compile(r'(?m)^\d{1,2}:\d{2}:\d{2}(?: [AP]M)? - ')
def normalize(row):return CLOCK.sub('',row['stdout']).replace(row['cwd'],'<ROOT>')

def classic_expectation(native, case, phase):
    text=native
    text=re.sub(r"(?m)^(Building project |Updating (?:unchanged )?output timestamps of project )'([^']+)'",lambda m:m[1]+"'<ROOT>/"+m[2]+"'",text)
    text=re.sub(r"(?m)^Skipping build of project '([^']+)' because its dependency '([^']+)'",lambda m:"Skipping build of project '<ROOT>/"+m[1]+"' because its dependency '<ROOT>/"+m[2]+"'",text)
    text=re.sub(r"(is older than input ')(lib|app)/dist/index.d.ts'",r"\1\2'",text)
    if phase=='empty-clean-dry':text='A non-dry build would delete the following files: \n\n'
    current="Project 'leaf/tsconfig.json' is up to date because newest input 'leaf/index.ts' is older than output 'leaf/dist/tsconfig.tsbuildinfo'\n\n"
    types="Project 'leaf/tsconfig.json' is up to date with .d.ts files from its dependencies\n\n"
    dry_update="A non-dry build would update timestamps for output of project '<ROOT>/leaf/tsconfig.json'\n\n"
    if case in ('chain','chain-stop'):
        if phase in ('implementation-dry','api-dry','touch-dry'):
            text=text.replace(types+dry_update,current+"Project '<ROOT>/leaf/tsconfig.json' is up to date\n\n")
        if phase in ('implementation','touch'):text=text.replace(current,types+"Updating output timestamps of project '<ROOT>/leaf/tsconfig.json'...\n\n")
        if phase=='error-dry' or (case=='chain' and phase=='error'):
            reason="Project 'leaf/tsconfig.json' is out of date because output 'leaf/dist/tsconfig.tsbuildinfo' is older than input 'app'\n\n"
            if phase=='error-dry':text=text.replace(types+dry_update,reason+"A non-dry build would build project '<ROOT>/leaf/tsconfig.json'\n\n")
            else:text=text.replace(types+"Updating output timestamps of project '<ROOT>/leaf/tsconfig.json'...\n\n",reason+"Building project '<ROOT>/leaf/tsconfig.json'...\n\nUpdating unchanged output timestamps of project '<ROOT>/leaf/tsconfig.json'...\n\n")
    if case=='noemit' and phase=='touch':text=text.replace("Updating output timestamps of project '<ROOT>/lib/tsconfig.json'...\n\n",'')
    return text

parser=argparse.ArgumentParser(description=__doc__)
for name in ('home','classic','native','output'):parser.add_argument('--'+name,type=Path,required=True)
parser.add_argument('--case',action='append',choices=CASES)
args=parser.parse_args()
r=args.output.resolve();r.mkdir(parents=True,exist_ok=False)
shutil.copyfile(__file__,r/'runner.py')
engines={name:getattr(args,name).resolve() for name in ('home','classic','native')}
rows=[]
report={'passed':False,'observations':rows,'failures':[],'compilers':{},'version_differences':[
 'Home targets native 7.0.2 build exit policy; classic counts successful project work.',
 'Classic uses absolute action paths and reference directory names; native uses relative action paths and changed declaration paths.',
 'Classic/native differ in chain timestamp planning, retained forced signatures and recovery; exact version expectations are checked.',
 'Native empty dry-clean is silent; classic prints an empty deletion heading. Native updates noEmit build-info on same-text saves; classic leaves it untouched.',
 'Build-info hashes/schema/libraries vary; logical file identities, roots, diagnostic spans, pending emit and signature transitions are compared.',
 'Native 7.0.2 panics in getLatestChangedDtsMTime during dry relocation of build info; this exact phase uses the completed classic plan. The native panic and zero writes are asserted.',
 'SDK noEmit incremental checks cache provisional declaration shapes despite missing emit signatures. Home stores only established emitted signatures. Both representations and transitions are asserted separately.']}
def check(ok,label):
 if not ok:report['failures'].append(label)
for name,exe in engines.items():
 p=_run_process_group([str(exe),'--version'],capture_output=True,text=True,timeout=15)
 assert p.returncode==0 and not p.stderr
 if name!='home':assert p.stdout.strip()==('Version 5.7.3' if name=='classic' else 'Version 7.0.2')
 report['compilers'][name]={'path':str(exe),'sha256':c.digest(exe),'version':p.stdout}
report['compilers']['classic']['implementation_sha256']=c.digest(engines['classic'].parent.parent/'lib/_tsc.js')
for case in args.case or CASES:
 for e,exe in engines.items():
  d=r/case/e;d.mkdir(parents=True)
  def put(p,v):
   q=d/p;q.parent.mkdir(parents=True,exist_ok=True);q.write_text(v if isinstance(v,str) else json.dumps(v,indent=2)+'\n')
  opts={'composite':True,'strict':True,'target':'ESNext','module':'ESNext','noEmitOnError':True,'outDir':'dist'}
  projects=['lib','app','spare']+(['leaf'] if case in ('chain','chain-stop') else [])
  if case=='noemit':projects=['lib'];opts['noEmit']=True
  cfg={p:{'compilerOptions':dict(opts),'files':['index.ts']} for p in projects}
  cfg['lib']['compilerOptions'].update(sourceMap=True,declarationMap=True)
  if case=='emit-errors':cfg['lib']['compilerOptions']['noEmitOnError']=False
  if case=='declaration-only':
   for v in cfg.values():v['compilerOptions']['emitDeclarationOnly']=True
  if case!='noemit':cfg['app']['references']=[{'path':'../lib'}]
  if case in ('chain','chain-stop'):cfg['leaf']['references']=[{'path':'../app'}]
  if case=='inherited':
   put('base.json',{'compilerOptions':{'composite':True,'noEmitOnError':True}})
   for v in cfg.values():
    v['extends']='../base.json';del v['compilerOptions']['composite'];del v['compilerOptions']['noEmitOnError']
  put('tsconfig.json',{'files':[],'references':[{'path':'./lib'}] if case=='noemit' else [{'path':'./leaf' if case in ('chain','chain-stop') else './app'},{'path':'./spare'}]})
  for p,v in cfg.items():put(p+'/tsconfig.json',v)
  put('lib/index.ts','export const value: number = 1;\n')
  if case!='noemit':
   put('app/index.ts','import { value } from "../lib/index";\nexport const result: number = value;\n');put('spare/index.ts','export const spare: number = 1;\n')
  if case in ('chain','chain-stop'):put('leaf/index.ts','import { result } from "../app/index";\nexport const final: number = result;\n')
  put('lib/dist/sentinel.js','// another tool owns this\n')
  if case=='declaration-only':put('lib/dist/index.js','// another tool owns this too\n')
  stages=[('cold-dry',['--dry','--verbose']),('initial',['--verbose']),('current-dry',['--dry','--verbose']),('current',['--verbose']),('implementation-dry',['--dry','--verbose']),('implementation',['--verbose']),('api-dry',['--dry','--verbose']),('api',['--verbose']),('retained-dry',['--dry','--verbose']),('retained',['--verbose']),('forced-dry',['--force','--dry','--verbose']),('forced',['--force','--verbose']),('error-dry',['--dry','--verbose']),('error',['--verbose']),('error-forced',['--force','--verbose']),('recover',['--verbose']),('clean-dry',['--clean','--dry']),('clean',['--clean']),('empty-clean-dry',['--clean','--dry']),('rebuild',['--verbose'])]
  if case=='configuration':
   stages=[('cold-dry',['--dry','--verbose']),('initial',['--verbose']),('current-dry',['--dry','--verbose']),('relocate-dry',['--dry','--verbose']),('relocate',['--verbose']),('add-root-dry',['--dry','--verbose']),('add-root',['--verbose']),('remove-root-dry',['--dry','--verbose']),('remove-root',['--verbose']),('retired-dry',['--dry','--verbose']),('clean-dry',['--clean','--dry']),('clean',['--clean']),('empty-clean-dry',['--clean','--dry']),('rebuild',['--verbose'])]
  if case=='js-input':
   cfg['lib']={'compilerOptions':{'allowJs':True},'files':['source.js']}
   put('lib/tsconfig.json',cfg['lib']);put('lib/source.js','export const value = 1;\n');put('lib/tsconfig.tsbuildinfo','{}\n')
   put('tsconfig.json',{'files':[],'references':[{'path':'./lib'}]})
   stages=[('clean-dry',['--clean','--dry']),('clean',['--clean']),('empty-clean-dry',['--clean','--dry'])]
  if case not in ('configuration','js-input'):
   stages[4:4]=[('current-dry-quiet',['--dry']),('force-current-dry',['--dry','--force','--verbose']),('force-current',['--force','--verbose']),('touch-dry',['--dry','--verbose']),('touch',['--verbose'])]
   stages.insert(next(i for i,v in enumerate(stages) if v[0]=='retained'),('retained-dry-quiet',['--dry']))
  records={}
  for phase,flags in stages:
   if phase=='touch-dry':os.utime(d/'lib/index.ts',None)
   if phase=='implementation-dry':put('lib/index.ts','export const value: number = 2;\n')
   if phase=='api-dry':put('lib/index.ts','export const value: string = "ok";\n')
   if phase=='error-dry':put('lib/index.ts','export const value: string = 3;\n')
   if phase=='recover':put('lib/index.ts','export const value: number = 1;\n')
   if phase=='relocate-dry':cfg['lib']['compilerOptions'].update(outDir='bin',declarationDir='types',tsBuildInfoFile='state/cache.tsbuildinfo');put('lib/tsconfig.json',cfg['lib'])
   if phase=='add-root-dry':
    cfg['lib']['files'].append('helper.ts');put('lib/helper.ts','export const helper: number = 7;\n');put('lib/tsconfig.json',cfg['lib'])
   if phase=='remove-root-dry':cfg['lib']['files']=['index.ts'];put('lib/tsconfig.json',cfg['lib'])
   if phase=='retired-dry':put('lib/helper.ts','export const helper: number = "wrong";\n')
   command=[str(exe),'--build',*(['app','spare'] if case=='multi-roots' else ['tsconfig.json']),'--pretty','false',*flags]
   if case in ('stop','chain-stop'):command.append('--stopBuildOnErrors')
   before=c.snapshot(d);p=_run_process_group(command,cwd=d,text=True,capture_output=True,timeout=30);after=c.snapshot(d)
   cap=r/'captures'/case/e/phase;cap.mkdir(parents=True)
   for f in after:
    dest=cap/f;dest.parent.mkdir(parents=True,exist_ok=True);shutil.copyfile(d/f,dest)
   row={'case':case,'engine':e,'phase':phase,'command':command,'cwd':str(d),'stdout':p.stdout,'stderr':p.stderr,'exit':p.returncode,'before':before,'after':after,'capture':str(cap.relative_to(r))}
   label=f'{case}/{e}/{phase}'
   native_crash=case=='configuration' and e=='native' and phase=='relocate-dry'
   if native_crash:
    check(p.returncode==2 and 'panic: runtime error: invalid memory address or nil pointer dereference' in p.stderr and '(*BuildTask).getLatestChangedDtsMTime' in p.stderr,label+': known SDK dry relocation panic')
   else:check(not p.stderr,label+': stderr')
   if '--dry' in flags:check(before==after,label+': dry leaves all bytes and timestamps untouched')
   for name,value in before.items():
    if name.endswith(('.ts','.json','.js')) and not name.endswith('.d.ts') and (name.endswith('/index.ts') or name.endswith('/helper.ts') or name.endswith('/source.js') or name.endswith('.json') or 'sentinel' in name):
     check(value==after.get(name),label+': authored/unrelated input '+name)
   if case=='declaration-only':check(before.get('lib/dist/index.js')==after.get('lib/dist/index.js'),label+': unrelated JS preserved')
   row['build_info']=s.info_summary(d,records,check,label)
   row['changed']=sorted(name for name in set(before)|set(after) if before.get(name)!=after.get(name))
   row['normalized_stdout']=normalize(row)
   rows.append(row);c.save(cap/'run.json',row);c.save(r/'report.json',report);print(label,'checked',flush=True)

indexed={(row['case'],row['engine'],row['phase']):row for row in rows}
def emitted_info(row):
 value=copy.deepcopy(row['build_info'])
 if row['case']=='noemit':
  phase=row['phase'];engine=row['engine']
  for info in value.values():
   expected_present=engine!='home' and phase in ('implementation','api-dry','api','retained-dry','retained-dry-quiet','retained','forced-dry','error','recover','clean-dry')
   expected_change=None if phase=='initial' else engine!='home' and phase in ('implementation','api','forced','error','error-forced','recover','rebuild')
   check(info['signature_present']=={'lib/index.ts':expected_present},f'noemit/{engine}/{phase}: exact provisional signature presence')
   check(info['changes']['lib/index.ts']['signature']==expected_change,f'noemit/{engine}/{phase}: exact provisional signature transition')
   check(info['pending']==info['missing_emit_signatures']==['lib/index.ts'],f'noemit/{engine}/{phase}: unestablished emit signature')
   info['signature_present']['lib/index.ts']=False
   info['changes']['lib/index.ts']['signature']=None if phase=='initial' else False
 return value
for row in rows:row['emitted_build_info']=emitted_info(row)
for row in rows:
 if row['engine']=='native':continue
 case,e,phase=row['case'],row['engine'],row['phase'];native=indexed[case,'native',phase];label=f'{case}/{e}/{phase}'
 expected=native['normalized_stdout'] if e=='home' else classic_expectation(native['normalized_stdout'],case,phase)
 if case=='configuration' and phase=='relocate-dry':
  expected=indexed[case,'classic',phase]['normalized_stdout']
  check("is older than input 'lib'" in expected and "A non-dry build would build project '<ROOT>/app/tsconfig.json'" in expected,label+': completed relocation plan')
 row['expected_stdout']=expected
 check(row['normalized_stdout']==expected,label+': exact versioned stream')
 if e=='home':check(row['exit']==(0 if case=='configuration' and phase=='relocate-dry' else native['exit']),label+': versioned exit')
 else:
  errors={line.split('/')[0] for line in row['stdout'].splitlines() if re.match(r'\w+/index.ts\(',line)}
  successful=any(name.endswith('.tsbuildinfo') and name.split('/')[0] not in errors for name in row['changed'])
  check(row['exit']==(2 if successful else 1) if errors else row['exit']==0,label+': classic exit')
 check(row['emitted_build_info']==native['emitted_build_info'],label+': logical build-info state')
 def outputs(value):return {p:v['sha256'] for p,v in value['after'].items() if p.endswith(('.js','.d.ts','.map'))}
 check(outputs(row)==outputs(native),label+': exact emitted bytes and file set')
 expected_changes=native['changed']
 if e=='classic' and case in ('chain','chain-stop') and phase in ('implementation','touch'):expected_changes=sorted(set(expected_changes)|{'leaf/dist/tsconfig.tsbuildinfo'})
 if e=='classic' and case=='noemit' and phase=='touch':expected_changes=[]
 check(row['changed']==expected_changes,label+': ownership and timestamp selection')
 c.save(r/row['capture']/'run.json',row)
report['passed']=not report['failures'];c.save(r/'report.json',report)
print(json.dumps({'passed':report['passed'],'observations':len(rows),'failures':report['failures']},indent=2))
raise SystemExit(0 if report['passed'] else 1)
