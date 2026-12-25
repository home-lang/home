#!/usr/bin/env python3
"""Installed reference controls for sourceRoot, mapRoot and inlineSources.

Run sequentially under the repository resource guard; no SDK downloads.
Raw bytes and hashes remain captured. Comparisons replace only each fixture's
absolute directory (including its URI-escaped spelling) with <ROOT> because
absolute map roots can cause the SDK to serialize absolute source filenames.
Imported-consumer mapping segments remain a separately tracked parity gap.
"""
from pathlib import Path
import argparse,base64,copy,importlib.util,json,selectors,shutil,subprocess,urllib.parse
spec=importlib.util.spec_from_file_location('inline_maps',Path(__file__).with_name('test-ts-inline-source-map.py'))
im=importlib.util.module_from_spec(spec);spec.loader.exec_module(im)
nc,w=im.nc,im.w
GOOD='export const x: number = 1;\n'
BAD='export const x: number = "bad";\n'
CONTROL=Path(__file__).with_name('test-ts-map-options-controls.json')
KEYS=('sourceMap','inlineSourceMap','inlineSources','sourceRoot','mapRoot','declarationMap')

def canonical(text,directory):
    return text.replace(urllib.parse.quote(str(directory),safe='/:@'),'<ROOT>').replace(str(directory),'<ROOT>')

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    for name in ('home','classic','native','output'):parser.add_argument('--'+name,type=Path,required=True)
    parser.add_argument('--controls-only',action='store_true');parser.add_argument('--watch',action='store_true');parser.add_argument('--grammar',action='store_true');parser.add_argument('--case',action='append')
    args=parser.parse_args();root=args.output.resolve();root.mkdir(parents=True,exist_ok=False);shutil.copyfile(__file__,root/'runner.py')
    engines={k:getattr(args,k).resolve() for k in (('classic','native') if args.controls_only else ('home','classic','native'))}
    report={'passed':False,'compilers':{},'observations':[],'failures':[], 'version_differences':[
        'Native diagnostics/exits are Home policy; classic differences are pinned from SDK-only controls.',
        'Only fixture absolute roots and watch clock/complete repeated SDK cycles are normalized; raw streams and output bytes are retained.',
        'Home nonincremental build records retain full validated state; SDK records are minimal.',
        'Home retains established declaration signatures only and preserves byte-identical outputs during active watch.']}
    def check(ok,label):
        if not ok:report['failures'].append(label)
    for engine,exe in engines.items():
        r=subprocess.run([str(exe),'--version'],capture_output=True,text=True,timeout=15);assert r.returncode==0 and not r.stderr
        if engine!='home':assert r.stdout.strip()=='Version '+{'classic':'5.7.3','native':'7.0.2'}[engine]
        report['compilers'][engine]={'path':str(exe),'sha256':im.digest(exe),'version':r.stdout}
    report['compilers']['classic']['implementation_sha256']=im.digest(engines['classic'].parent.parent/'lib/_tsc.js')
    def record(case,mode,engine,phase,d,cmd,before,authored,run):
        after=im.snapshot(d);capture=root/'captures'/case/engine/phase;shutil.copytree(d,capture)
        label='/'.join((case,engine,phase));row={'case':case,'mode':mode,'engine':engine,'phase':phase,'cwd':str(d),'command':cmd,'before':before,'authored_before':authored,'after':after,'capture':str(capture.relative_to(root)),**run}
        row['changed']=sorted(n for n in set(before)|set(after) if before.get(n)!=after.get(n) and n.endswith(('.js','.d.ts','.map','.tsbuildinfo')))
        row['info']={str(p.relative_to(d)):json.loads(p.read_text()) for p in d.rglob('*.tsbuildinfo')}
        row['build_info']=nc.summarize(d)
        row['map_options']={n:{k:v for k,v in info.get('options',{}).items() if k in KEYS} for n,info in row['info'].items()}
        row['normalized_stdout']=canonical(nc.c.watch_payload(run['stdout']) if args.watch else nc.o.CLOCK.sub('',run['stdout']),d)
        check(not run['stderr'],label+': stderr')
        if args.watch:
            check(run.get('exit') is None and not run.get('timeout'),label+': live complete watch cycle')
            prefix='Starting compilation in watch mode...\n' if phase=='initial' or phase.startswith('restart-') else 'File change detected. Starting incremental compilation...\n'
            payload=row['normalized_stdout'];change='File change detected. Starting incremental compilation...\n'
            # Retain every diagnostic line; permit only complete duplicate SDK cycles.
            cycle=payload.split(change)[0] if prefix!=change else change+payload[len(change):].split(change)[0]
            check(payload.startswith(prefix) and cycle.endswith('Watching for file changes.\n'),label+': framed watch stream')
            repeated=change+cycle[len(prefix):]
            check(payload in [cycle+repeated*i for i in range(1 if engine=='home' else 3)],label+': duplicate cycle policy')
            row['normalized_stdout']=cycle
        for n,v in authored.items():
            if n.endswith('.json') or n.endswith('unrelated.js') or (n.endswith('.ts') and not n.endswith('.d.ts')):check(after.get(n)==v,label+': authored/untouched '+n)
        if '--dry' in cmd:check(before==after,label+': dry writes')
        row['outputs']={};row['maps']={}
        for n in after:
            if not n.endswith(('.js','.d.ts','.map')):continue
            text=(d/n).read_text();row['outputs'][n]=canonical(text,d)
            sm=None
            if n.endswith('.map'):sm=json.loads(text)
            elif '//# sourceMappingURL=data:application/json;base64,' in text:
                body,encoded=text.rsplit('//# sourceMappingURL=data:application/json;base64,',1)
                sm=json.loads(base64.b64decode(encoded,validate=True));check(body.endswith('\n'),label+': inline separator')
            if sm is None:continue
            check(sm['version']==3 and bool(sm['mappings']) and bool(sm['sources']),label+': real V3 map '+n)
            check(sm['file']==Path(n.removesuffix('.map')).name,label+': map generated filename '+n)
            if n.endswith('.d.ts.map'):check('sourcesContent' not in sm,label+': declaration map embeds no source')
            if 'sourcesContent' in sm and n in row['changed']:
                authored_sources=[(d/x).read_text() for x in authored if x.endswith('.ts') and not x.endswith('.d.ts')]
                check(all(s in authored_sources for s in sm['sourcesContent']),label+': current embedded source '+n)
            row['maps'][n]=json.loads(canonical(json.dumps(sm),d))
            # Inline bytes include base64: replace the fixture root inside the
            # decoded JSON, then encode again, leaving every other byte intact.
            if not n.endswith('.map'):
                decoded=base64.b64decode(encoded,validate=True).decode()
                row['outputs'][n]=canonical(body,d)+'//# sourceMappingURL=data:application/json;base64,'+base64.b64encode(canonical(decoded,d).encode()).decode()
        for n,info in row['info'].items():
            check(info['version']=={'home':'5.6.0','classic':'5.7.3','native':'7.0.2'}[engine],label+': versioned state')
            roots=row['build_info'].get(n,{}).get('roots',[])
            own_error=any(source+'(' in row['stdout'] for source in roots)
            if n.startswith(('lib/','app/')):own_error=own_error or n.split('/')[0]+'/tsconfig.json(' in row['stdout']
            if len(row['info'])==1:own_error=own_error or 'error TS' in row['stdout']
            if engine=='home' and n in row['changed'] and own_error:
                check(info.get('errors') or any(isinstance(v,list) for v in info.get('semanticDiagnosticsPerFile',[])) or info.get('emitDiagnosticsPerFile'),label+': retained error state')
        report['observations'].append(row);(capture/'run.json').write_text(json.dumps(row,indent=2)+'\n');(root/'report.json').write_text(json.dumps(report,indent=2)+'\n');print(label+' captured',flush=True)
    cases=[('plain-project','project','plain'),('incremental-project','project','incremental'),('composite-project','project','composite'),('references-build','build','references'),('plain-build','build','plain'),('noemit-project','project','noemit'),('nocheck-build','build','nocheck'),('direct','direct','incremental')]
    if args.watch:cases=[(mode+'-'+flag,mode,flag) for mode in ('project','build') for flag in ('config','override')]
    if args.grammar:cases=[('grammar-'+mode,mode,'grammar') for mode in ('project','build','direct')]
    for case,mode,kind in cases:
        if args.case and case not in args.case:continue
        for engine,exe in engines.items():
            d=root/case/engine;d.mkdir(parents=True)
            def put(name,value):
                p=d/name;p.parent.mkdir(parents=True,exist_ok=True);w.publish(p,value if isinstance(value,str) else json.dumps(value,indent=2)+'\n')
            co={'strict':True,'target':'ESNext','module':'ESNext','noEmitOnError':True,'sourceMap':True,'declaration':True,'declarationMap':True,'sourceRoot':'inherited/source','mapRoot':'','inlineSources':False}
            if kind!='plain':co['incremental']=True
            if kind in ('composite','references') or (args.watch and mode=='build'):co['composite']=True
            if kind=='noemit':co['noEmit']=True
            if kind=='nocheck':co['noCheck']=True
            projects=['lib','app'] if kind=='references' or (args.watch and mode=='build') else ['lib']
            def save_base():put('base.json',{'compilerOptions':co})
            source='src space/sub/index.ts'
            if mode=='direct':put(source,GOOD);put('src space/other.ts',GOOD)
            else:
                save_base()
                for project in projects:
                    cfg={'extends':'../base.json','compilerOptions':{'outDir':'dist','rootDir':'src space','declarationDir':'types'},'files':[source,'src space/other.ts']}
                    if project=='app':cfg['references']=[{'path':'../lib'}]
                    put(project+'/tsconfig.json',cfg);put(project+'/'+source,GOOD);put(project+'/src space/other.ts',GOOD)
                put('tsconfig.json',{'files':[],'references':[{'path':'./'+projects[-1]}]})
            put('lib/dist/unrelated.js','// another tool owns this\n')
            command=[str(exe)]
            if mode=='direct':
                command += [source,'src space/other.ts','--target','ESNext','--module','ESNext','--strict','--noEmitOnError','--declaration','--declarationMap','--sourceMap','--outDir','dist','--declarationDir','types','--incremental','--tsBuildInfoFile','state.tsbuildinfo']
                if engine!='classic':command+=['--ignoreConfig']
            else:command+=['--build' if mode=='build' else '--project','tsconfig.json' if mode=='build' else 'lib']
            command+=['--pretty','false']
            values={'sourceRoot':'','mapRoot':'','inlineSources':False,'sourceMap':True,'inlineSourceMap':False}
            def flags(values):
                return [part for k,v in values.items() if v != '' for part in ('--'+k,str(v).lower() if isinstance(v,bool) else v)]
            stages=[('initial',None),('sources',{'inlineSources':True}),('current',{}),('sources-off',{'inlineSources':False}),('source-relative',{'sourceRoot':'../source space'}),('source-url',{'sourceRoot':'https://example.test/src space'}),('map-relative',{'sourceRoot':'','mapRoot':'../maps space','inlineSources':True}),('map-absolute',{'mapRoot':'/virtual/maps space'}),('map-url',{'mapRoot':'https://example.test/maps'}),('combined',{'sourceRoot':'app://code/','mapRoot':'../maps'}),('cleared',{'sourceRoot':'','mapRoot':'','inlineSources':False}),('inline',{'sourceMap':False,'inlineSourceMap':True,'sourceRoot':'https://example.test/code','inlineSources':True}),('conflict',{'mapRoot':'maps'}),('recover-options',{'mapRoot':''}),('error',{}),('retained',{}),('recover',{}),('last-wins',{}),('declarations',{}),('return-js',{})]
            if mode=='build':stages += [('dry',{}),('force',{}),('clean-dry',{}),('clean',{}),('rebuild',{})]
            if args.watch:stages=[('initial',None),('sources',{'inlineSources':True}),('source-relative',{'sourceRoot':'../source space'}),('map-relative',{'sourceRoot':'','mapRoot':'../maps space'}),('error',{}),('map-url',{'mapRoot':'https://example.test/maps'}),('recover',{}),('inline',{'mapRoot':'','sourceMap':False,'inlineSourceMap':True}),('restart-on',{}),('restart-off',{})]
            if args.grammar:
                stages=[('initial',[]),('source-missing',['--sourceRoot']),('map-missing',['--mapRoot']),
                        ('source-next-option',['--sourceRoot','--noEmit']),('map-next-option',['--mapRoot','--noEmit']),
                        ('sources-implicit',['--inlineSources']),('sources-false',['--inlineSources','false']),
                        ('aliases',['--INLINESOURCES','true','-sourceRoot','../alias source','--MAPROOT','../alias maps']),
                        ('last-empty',['--sourceRoot','first','--sourceRoot','','--mapRoot','first','--mapRoot','']),
                        ('source-url',['--sourceRoot','https://example.test/source']),('map-url',['--mapRoot','https://example.test/maps']),
                        ('sources-no-map',['--sourceMap','false','--declarationMap','false','--inlineSources']),
                        ('source-no-map',['--sourceMap','false','--declarationMap','false','--sourceRoot','x']),
                        ('map-no-map',['--sourceMap','false','--declarationMap','false','--sourceRoot','','--mapRoot','x']),
                        ('empty-no-map',['--sourceMap','false','--declarationMap','false','--sourceRoot','','--mapRoot','']),
                        ('inline-conflict',['--sourceMap','false','--inlineSourceMap','true','--mapRoot','maps'])]
                for phase,selected in stages:
                    before=im.snapshot(d);cmd=command+selected;run=subprocess.run(cmd,cwd=d,capture_output=True,text=True,timeout=30)
                    record(case,mode,engine,phase,d,cmd,before,before,{'stdout':run.stdout,'stderr':run.stderr,'exit':run.returncode})
                continue
            process=selector=None
            def stop():
                if process is None:return
                process.terminate()
                try:process.wait(timeout=5)
                except subprocess.TimeoutExpired:process.kill();process.wait()
                selector.close();process.stdout.close();process.stderr.close()
            try:
                for phase,changes in stages:
                    before=im.snapshot(d)
                    if phase in ('error','recover'):put(source if mode=='direct' else 'lib/'+source,BAD if phase=='error' else GOOD)
                    if changes is not None:values.update(changes)
                    selected=flags(values) if changes is not None else []
                    if mode=='project' and not args.watch and changes:
                        # Classic 5 rejects empty CLI roots; native 7 accepts them.
                        # Grammar controls pin that difference. Lifecycle clears roots
                        # in config; nonempty CLI values override
                        # deliberately different inherited values.
                        co.update(values)
                        if values['sourceRoot']:co['sourceRoot']='inherited/source'
                        if values['mapRoot']:co['mapRoot']='inherited/maps'
                        co['inlineSources']=not values['inlineSources']
                        save_base()
                    if mode=='build' or args.watch:
                        if changes:
                            co.update(changes);save_base()
                        selected=[]
                    if phase=='last-wins' and mode!='build':selected=['--inlineSources','false','--sourceRoot','ignored','--mapRoot','ignored',*flags(values)]
                    if phase=='declarations':selected+=['--emitDeclarationOnly']
                    if phase=='return-js':selected+=['--emitDeclarationOnly','false']
                    selected += {'dry':['--dry'],'force':['--force'],'clean-dry':['--clean','--dry'],'clean':['--clean']}.get(phase,[])
                    if args.watch:
                        if phase.startswith('restart-'):stop();process=None
                        if process is None:
                            override=[]
                            if kind=='override' and mode=='project':override=['--inlineSources','false','--sourceRoot','override/source','--mapRoot','override/maps']
                            if kind=='override' and mode=='build':override=['--sourceMap','true','--inlineSourceMap','false']
                            if phase=='restart-on' and mode=='project':override=['--inlineSources','true','--sourceRoot','restart/source']
                            if phase=='restart-off' and mode=='project':override=['--inlineSources','false']
                            cmd=command+['--watch','--preserveWatchOutput',*override]
                            authored=im.snapshot(d);process=subprocess.Popen(cmd,cwd=d,stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=0,start_new_session=True)
                            selector=selectors.DefaultSelector();selector.register(process.stdout,selectors.EVENT_READ,'stdout');selector.register(process.stderr,selectors.EVENT_READ,'stderr')
                        else:authored=im.snapshot(d)
                        record(case,mode,engine,phase,d,cmd,before,authored,w.wait(process,selector))
                    else:
                        cmd=command+selected;authored=im.snapshot(d);run=subprocess.run(cmd,cwd=d,capture_output=True,text=True,timeout=30)
                        record(case,mode,engine,phase,d,cmd,before,authored,{'stdout':run.stdout,'stderr':run.stderr,'exit':run.returncode})
            finally:stop()
    indexed={(r['case'],r['engine'],r['phase']):r for r in report['observations']}
    comparable=('normalized_stdout','exit','changed','build_info','map_options','outputs','maps')
    differences={}
    for row in report['observations']:
        if row['engine']!='classic':continue
        native=indexed[row['case'],'native',row['phase']];diff={k:row.get(k) for k in comparable if row.get(k)!=native.get(k)}
        if diff:differences[row['case']+'/'+row['phase']]=diff
    if args.controls_only:(root/'reference-differences.json').write_text(json.dumps(differences,indent=2)+'\n')
    else:
        controls=json.loads(CONTROL.read_text())['grammar' if args.grammar else 'watch' if args.watch else 'matrix'];shutil.copyfile(CONTROL,root/CONTROL.name)
        for k,v in differences.items():check(v==controls.get(k),k+': pinned SDK difference')
        for row in report['observations']:
            if row['engine']=='native':continue
            case,engine,phase=(row[k] for k in ('case','engine','phase'));label='/'.join((case,engine,phase));native=indexed[case,'native',phase];expected=copy.deepcopy(native)
            if engine=='classic':expected.update(controls.get(case+'/'+phase,{}))
            for key in ('normalized_stdout','exit','outputs','maps'):check(row.get(key)==expected.get(key),label+': '+key)
            if engine=='home':
                if args.watch and (row['mode']=='build' or (phase!='initial' and not phase.startswith('restart-'))):
                    retained=[n for n in expected['changed'] if n.endswith(('.js','.d.ts','.map')) and n in row['before'] and row['before'][n]==row['after'].get(n) and n in native['before'] and native['before'][n]['sha256']==native['after'].get(n,{}).get('sha256')]
                    expected['changed']=[n for n in expected['changed'] if n not in retained];row['retained_identical_outputs']=retained
                for n,info in expected['build_info'].items():
                    if info.get('schema')=='nonincremental':
                        actual=row['build_info'].get(n,{})
                        check(row['info'].get(n,{}).get('homeIncremental') is False,label+': nonincremental ownership')
                        check(actual.get('roots')==['lib/src space/other.ts','lib/src space/sub/index.ts'] and actual.get('check_pending')==info.get('check_pending'),label+': retained roots/validation')
                        expected['build_info'][n]=actual;expected['map_options'][n]=row['map_options'].get(n,{})
                    elif case=='noemit-project':info['signature_present']={k:False for k in info.get('signature_present',{})}
            for key in ('changed','build_info','map_options'):check(row[key]==expected[key],label+': '+key)
    report['passed']=not report['failures'];(root/'report.json').write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps({'passed':report['passed'],'observations':len(report['observations']),'failures':report['failures']},indent=2));raise SystemExit(0 if report['passed'] else 1)

if __name__=='__main__':main()
