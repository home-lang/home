#!/usr/bin/env python3
"""noCheck project/solution watch controls with base-config edits and restarts.

Only clock decorations and repeated complete SDK watch cycles are normalized.
Output snapshots precede edits, preventing fast watchers from hiding writes.
"""
from pathlib import Path
import argparse, copy, importlib.util, json, selectors, shutil, subprocess

def module(name,file):
    spec=importlib.util.spec_from_file_location(name,Path(__file__).with_name(file));m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m
n=module('nocheck','test-ts-no-check.py');c=n.c;w=module('watch','test-ts-config-watch.py')
START='Starting compilation in watch mode...\n';CHANGE='File change detected. Starting incremental compilation...\n'
PHASES=('initial','base-check','base-uncheck','syntax','restart-syntax','semantic','recover','restart-check','checked-error','restart-uncheck','final')
CASES={mode+'-'+flag:(mode,flag,False) for mode in ('project','build') for flag in ('config','on','off')}
CASES['references-config']=('build','config',True);CASES['references-on']=('build','on',True)

def main():
    p=argparse.ArgumentParser(description=__doc__)
    for k in ('home','classic','native','output'):p.add_argument('--'+k,type=Path,required=True)
    p.add_argument('--case',action='append',choices=CASES);a=p.parse_args();root=a.output.resolve();root.mkdir(parents=True,exist_ok=False);shutil.copyfile(__file__,root/'runner.py')
    engines={k:getattr(a,k).resolve() for k in ('home','classic','native')}
    report={'passed':False,'observations':[],'failures':[],'compilers':{},'version_differences':['Home preserves identical emitted bytes during active watch rebuilds; SDKs may rewrite identical artifacts. Exact differing write selections are checked.', 'Raw watch clocks and repeated complete SDK cycles are captured and only those decorations are normalized.', 'Home keeps a conservative per-file unchecked marker on syntax failures; native can rely on global errors/checkPending. Home signatures require actual emitted declarations, while SDKs can retain provisional shapes.']}
    def check(ok,label):
        if not ok:report['failures'].append(label)
    for k,exe in engines.items():
        r=subprocess.run([str(exe),'--version'],capture_output=True,text=True,timeout=15);assert not r.returncode and not r.stderr
        if k!='home':assert r.stdout.strip()==('Version 5.7.3' if k=='classic' else 'Version 7.0.2')
        report['compilers'][k]={'path':str(exe),'sha256':c.digest(exe),'version':r.stdout}
    report['compilers']['classic']['implementation_sha256']=c.digest(engines['classic'].parent.parent/'lib/_tsc.js')
    for case in a.case or CASES:
        mode,flag,refs=CASES[case]
        for engine,exe in engines.items():
            d=root/case/engine;d.mkdir(parents=True)
            def put(name,value):
                path=d/name;path.parent.mkdir(parents=True,exist_ok=True);w.publish(path,value if isinstance(value,str) else json.dumps(value,indent=2)+'\n')
            co={'strict':True,'target':'ESNext','module':'ESNext','composite':True,'noEmitOnError':True,'noCheck':True,'sourceMap':not refs,'declarationMap':not refs}
            put('base.json',{'compilerOptions':co});projects=['lib','app','spare'] if refs else ['lib']
            for project in projects:
                cfg={'extends':'../base.json','compilerOptions':{'outDir':'dist'},'files':['index.ts']}
                if project=='app':cfg['references']=[{'path':'../lib'}]
                put(project+'/tsconfig.json',cfg);put(project+'/index.ts','import { x } from "../lib/index";\nexport const result: number = x;\n' if project=='app' else n.BAD if project=='lib' else n.GOOD)
                put(project+'/dist/unrelated.js','// another tool owns this\n')
            put('tsconfig.json',{'files':[],'references':[{'path':'./app'},{'path':'./spare'}] if refs else [{'path':'./lib'}]})
            process=None;selector=None;records={};source=n.BAD
            selected=[] if flag=='config' else ['--noCheck','false' if flag=='off' else 'true','--noCheck','false' if flag=='off' else 'true']
            def stop():
                if process is None:return
                process.terminate()
                try:process.wait(timeout=5)
                except subprocess.TimeoutExpired:process.kill();process.wait()
                selector.close();process.stdout.close();process.stderr.close()
            try:
                for phase in PHASES:
                    before=c.snapshot(d)
                    if phase.startswith('base-'):co['noCheck']=phase=='base-uncheck';put('base.json',{'compilerOptions':co})
                    if phase in ('syntax','semantic','recover','checked-error','final'):
                        source={'syntax':n.SYNTAX,'semantic':n.BAD,'recover':n.GOOD,'checked-error':n.BAD,'final':'export const x: number = 2;\n'}[phase];put('lib/index.ts',source)
                    if phase.startswith('restart-'):
                        stop();process=None
                        if phase!='restart-syntax':selected=['--noCheck','false' if phase=='restart-check' else 'true']
                    authored=c.snapshot(d)
                    if process is None:
                        command=[str(exe),'--build' if mode=='build' else '--project','tsconfig.json' if mode=='build' else str(d/'lib/tsconfig.json'),'--watch','--pretty','false','--preserveWatchOutput',*selected]
                        process=subprocess.Popen(command,cwd=d,stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=0,start_new_session=True);selector=selectors.DefaultSelector();selector.register(process.stdout,selectors.EVENT_READ,'stdout');selector.register(process.stderr,selectors.EVENT_READ,'stderr')
                    run=w.wait(process,selector);after=c.snapshot(d);capture=root/'captures'/case/engine/phase;shutil.copytree(d,capture);label=f'{case}/{engine}/{phase}'
                    check(process.poll() is None and run.get('exit') is None,label+': lifetime');check(not run['stderr'],label+': stderr');check(not run.get('timeout'),label+': watch cycle')
                    for name,value in authored.items():
                        if name.endswith(('/index.ts','.json','/unrelated.js')):check(after.get(name)==value,label+': authored/unrelated '+name)
                    no_check=selected[-1]=='true' if selected else co['noCheck']
                    diag='lib/index.ts(1,26): error TS1109: Expression expected.\n' if source==n.SYNTAX else "lib/index.ts(1,14): error TS2322: Type 'string' is not assignable to type 'number'.\n" if source==n.BAD and not no_check else ''
                    count=diag.count('error TS');body=diag+f'Found {count} error{"" if count==1 else "s"}. Watching for file changes.\n';expected=(START if phase=='initial' or phase.startswith('restart-') else CHANGE)+body
                    payload=c.watch_payload(run['stdout']);check(payload in [expected+(CHANGE+body)*i for i in range(1 if engine=='home' else 3)],label+': complete stream')
                    if diag:
                        for name,value in before.items():
                            if name.startswith('lib/') and name.endswith(('.js','.d.ts','.map')):check(after.get(name)==value,label+': suppressed timestamp '+name)
                    row={'case':case,'engine':engine,'phase':phase,'command':command,'cwd':str(d),'before':before,'authored_before':authored,'after':after,'capture':str(capture.relative_to(root)),**run,'normalized_stdout':payload,'build_info':n.summarize(d),'raw_root_records':n.o.validate_records(d,records,engine,check,label),'changed':sorted(name for name in set(before)|set(after) if name.endswith(('.js','.d.ts','.map','.tsbuildinfo')) and before.get(name)!=after.get(name))}
                    report['observations'].append(row);c.save(capture/'run.json',row);c.save(root/'report.json',report);print(label,'captured',flush=True)
            finally:stop()
    indexed={(r['case'],r['engine'],r['phase']):r for r in report['observations']}
    for row in report['observations']:
        if row['engine']=='native':continue
        native=indexed[row['case'],'native',row['phase']];label=f"{row['case']}/{row['engine']}/{row['phase']}"
        outputs=lambda r:{name:v['sha256'] for name,v in r['after'].items() if name.endswith(('.js','.d.ts','.map'))}
        check(outputs(row)==outputs(native),label+': emitted bytes/file set')
        changes=native['changed']
        if row['engine']=='home' and not row['phase'].startswith('restart-') and row['phase']!='initial':
            changes=[name for name in changes if name.endswith('.tsbuildinfo') or native['before'].get(name,{}).get('sha256')!=native['after'].get(name,{}).get('sha256')]
        check(row['changed']==changes,label+': timestamp selection')
        expected_info=copy.deepcopy(native['build_info'])
        for name,info in expected_info.items():
            if row['engine']=='classic' and row['phase'] in ('syntax','restart-syntax') and name.startswith('lib/') and not info['pending']:info['pending']=['lib/index.ts']
            if row['phase'] in ('syntax','restart-syntax') and name.startswith('lib/') and (row['engine']=='home' or not row['case'].endswith('-off')):info['semantic_pending']=['lib/index.ts']
            if row['engine']=='home':
                for source,value in info['signature_present'].items():
                    output=str(Path(source).parent/'dist'/(Path(source).stem+'.d.ts'))
                    if value and output not in row['after']:info['signature_present'][source]=False
        check(row['build_info']==expected_info,label+': versioned build-info')
    report['passed']=not report['failures'];c.save(root/'report.json',report);print(json.dumps({'passed':report['passed'],'observations':len(report['observations']),'failures':report['failures']},indent=2));raise SystemExit(0 if report['passed'] else 1)
if __name__=='__main__':main()
