"""Run the archived replacement's own offline migration and runtime. Never run its GUI.
The input must already be a sealed copy under a disposable local run directory.
"""
from pathlib import Path
import json,os,plistlib,sys,subprocess,tempfile,shutil,struct

def check(test,msg):
    if not test: raise RuntimeError(msg)
    print("PASS",msg,flush=True)

def verified(app,copy):
    contents=app/'Contents'
    res=contents/'Resources'
    tool=res/'tools/prepare_mora.py'
    subprocess.run(['codesign','--verify','--strict','--deep',app],check=True)
    info=plistlib.loads((contents/'Info.plist').read_bytes())
    expected=plistlib.loads((Path(__file__).resolve().parents[2]/'Resources'/'Info.plist').read_bytes())
    check((info['CFBundleShortVersionString'],info['CFBundleVersion'],info['CFBundleIdentifier'])==
          (expected['CFBundleShortVersionString'],expected['CFBundleVersion'],'com.xinfan.p2p-downloads'),'signed mainline metadata')
    check(all((contents/x).is_file() for x in ('Frameworks/Sparkle.framework/Sparkle','Helpers/P2PFileOps',
            'PlugIns/MoraPlayback.bundle/Contents/MacOS/MoraPlayback','Resources/MORA_FRAME_V2',
            'Resources/p2p/frame_bridge.py','Resources/p2p/frame/cloud_stream.py','Resources/tools/capture-local.zsh',
            'Resources/readonly_host.py','Resources/frame_share.py','Resources/tools/prepare_mora.py',
            'Resources/Library/quality.js','Resources/Library/duplicates.js','Resources/frame/v2/drive_codes.py',
            'Resources/Library/item-tags.js','Resources/frame/v2/item_tags.py',
            'Resources/frame/v2/duplicates.py','Resources/frame/v2/titles.py')),'packaged client dependencies')
    plugin=plistlib.loads((contents/'PlugIns/MoraPlayback.bundle/Contents/Info.plist').read_bytes())
    check(plugin['CFBundleIdentifier']=='com.xinfan.p2p-downloads.playback' and plugin['MoraFrameProtocol']==2,
          'installed player resolves the production Frame protocol')
    check(info['CFBundleExecutable']=='P2PDownloads' and info['LSMinimumSystemVersion']=='15.0' and
          (res/'Library/mora.js').exists() and (res/'frame/v2/runtime.py').exists() and
          not any((res/x).exists() for x in ('MORA_RC','REPLACEMENT','WORKBENCH','MORA060','fetch-test.sb')),
          'main build has the production client and catalog with no pilot or test switches')
    check(not any((res/x).exists() for x in ('Samples','capture.json','v1','queue','drives.json','test-mounts','migration.json')) and
          not any(res.rglob('*.sqlite*')),'no fixture clips, local profiles or catalog in release')
    check(not any((res/'frame/v2'/name).exists() for name in ('personal.py','additions.py'))
          and 'class SGate' not in (res/'frame/v2/readonly.py').read_text()
          and not any(str(Path.home()).encode() in (contents/x).read_bytes()
                      for x in ('MacOS/P2PDownloads','Helpers/P2PFileOps')),
          'no pilot drive adapters or local build paths')
    with tempfile.TemporaryDirectory(prefix='frame-studio-test-',dir='/private/tmp') as scratch:
        base=Path(scratch);home=base/'home';home.mkdir()
        tmp=base/'tmp';tmp.mkdir()
        env=dict(PATH='/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin',HOME=str(home),TMPDIR=str(tmp),LANG='en_US.UTF-8')
        py='/opt/homebrew/bin/python3'
        def run(*cmd):
            return json.loads(subprocess.check_output([py,'-IBS',*cmd],cwd=base,env=env,timeout=60))
        tools=run(res/'runtime_check.py')
        check(tools['python']>=[3,10] and all(tools['executables'].values()),'Python and local media and transfer tools')
        # The launch executable must never use the 0.5.3 preferences when started in staging.
        profile=Path(tempfile.mkdtemp(prefix='frame-studio-test-',dir='/private/tmp'))
        profile.rmdir()
        try:
            stats=run(tool,copy)
            installed=run(tool,copy,'--output',profile)
            again=run(tool,copy,'--output',profile)
            check(again.get('repeated') and installed['identityDigest']==again['identityDigest'],'idempotent import from sealed copy')
            actual=installed['result']
            check(actual['allOldKeysMapped'] and actual['items']==stats['records'] and actual['favorites']==stats['favorites']
                  and actual['posters']==stats['covers'] and actual['online']==0,'all records, choices, legacy keys and posters; no video authorized')
            (profile/'home').mkdir(exist_ok=True)
            (profile/'checks').mkdir(exist_ok=True)
            (profile/'checks/native-sources').touch()
            (profile/'test-mounts').mkdir()
            env.update(HOME=str(profile/'home'),TMPDIR=str(profile/'tmp'),FRAME_V2_LAB=str(profile))
            variables=dict(STATE=profile,ORIGINAL=home/'.frame-meta',DATABASE=home/'db',P2P=home/'downloads',
                           PREFS=home/'prefs',SEED=home/'seed',DESKTOP=home/'desktop',DOWNLOADS=home/'downloads')
            prefix=['/usr/bin/sandbox-exec']
            for k,v in variables.items():prefix.extend(['-D',f'{k}={v}'])
            # Overlay a prohibition on all physical mounts, even with the replacement bundle.
            for name in ('readonly','runtime','share'):
                sb=base/(name+'.sb')
                sb.write_text((res/(name+'.sb')).read_text()+'\n(deny file-read* file-write* (subpath "/Volumes"))\n')
                probe='import os,sys;from pathlib import Path;p=Path(os.environ["FRAME_V2_LAB"]);assert not os.access(p/"v1",os.W_OK);assert not os.access(p/"migration.json",os.W_OK);assert os.access(p,os.W_OK)==(sys.argv[1]=="runtime")'
                subprocess.run(prefix+['-f',sb,py,'-IBS','-c',probe,name],env=env,cwd=profile,check=True,timeout=5)
            check(True,'all three sandbox profiles protect the rollback copy and migration receipt')
            def session(commands):
                req=b''.join(json.dumps(dict(method=k,params=v)).encode()+b'\n' for k,v in commands)
                output=subprocess.check_output(prefix+['-f',base/'runtime.sb',py,'-IBS',res/'host.py'],
                                               cwd=profile,env=env,input=req,timeout=50)
                return [json.loads(b) for b in output.splitlines()]
            def toggle(mode):return ('switchEngine',dict(active=mode,confirm=True,source=stats['digest']))
            before,series,review,frozen,denied=session([('snapshot',{}),('seriesChoices',{}),('duplicates',{}),toggle('v1'),('favorite',{})])
            groups=review['result']['groups']
            check(review['result']['items']==stats['records'] and sum(g['kind']=='exact' for g in groups)>=stats['pairs']
                  and all(g['action']!='merge' for g in groups if g['kind']=='version'),
                  'metadata-only duplicate review retains independent edits and editions')
            data=before['result']
            choices=series['result']
            check(len(choices)==len({s['series_uuid'] for s in choices})==stats['series'],'Fetch resolves series from the bundled catalog')
            check(len(data['items'])==stats['records'] and len(data['candidates'])==stats['candidates'] and
                  data['external']['count']==data['external']['local']['count']==0 and
                  all(not d['attachedSource'] for d in data['studio']['disks']),'mainline profile opens with historical metadata only')
            check(frozen['result']['active']=='v1' and denied['error']=='snapshot-read-only','read-only rollback guard')
            old,restored,live=session([('classic',{}),toggle('v2'),('snapshot',{})])
            check(len(old['result']['assets'])==stats['records'] and old['result']['frozen'],'restart retains fallback reader')
            check(restored['result']['active']=='v2' and live['result']['studio']['recovery']==data['studio']['recovery'],
                  'return to V2 without copying over edits')
            audit=session([('titleReview',{})])[0]['result']
            check(audit['counts']['total']==stats['translations'],'all captured translations checked by bundled engine')
            # Use only generated media and a synthetic marker. The release archive contains no demos.
            device=profile/'test-mounts/Example'
            folder=device/'Approved'
            folder.mkdir(parents=True)
            (device/'.fixture-volume').write_text('{"id":"archive-fixture"}')
            media=folder/'test.mp4'
            subprocess.run(['ffmpeg','-nostdin','-v','error','-f','lavfi','-i','color=c=cyan:s=128x72:d=1',
                            '-c:v','libx264','-threads','1',media],env=env,check=True)
            blob=media.read_bytes()
            shutil.copyfile(media,device/'excluded.mp4')
            grant=session([('approveSource',dict(path=str(folder),join=True,authorize=True))])[0]['result']
            scan,step,updated=session([('scan',dict(grant,authorize=True)),('step',{}),('snapshot',{})])
            check(scan['result']['total']==step['result']['added']==1 and updated['result']['external']['count']==1,
                  'native grant and isolated registration from release resources')
            registered=next(d for d in updated['result']['studio']['disks'] if d['slot']==grant['slot'])
            check(registered['codeState']=='saved' and registered['systemName']=='Example' and
                  registered['code'].startswith('D') and (device/'.frame-meta/v2/drive.json').is_file(),
                  'newly registered disk has a portable display code')
            marker=(device/'.frame-meta/volume.json').read_bytes()
            change=dict(action='driveProfile',slot=registered['slot'],volume=registered['volume'],
                        token=registered['profileToken'],alias='Sample')
            saved=session([('device',change)])[0]['result']
            renamed=next(d for d in saved['drives'] if d['id']==registered['volume'])
            check(renamed['label']==registered['code']+' · Sample' and
                  (device/'.frame-meta/volume.json').read_bytes()==marker,'editing the alias preserves the pinned marker')
            sample=next(row for row in saved['items'] if any(p['volume']==registered['volume'] for p in row['places']))
            edit=dict(id=sample['id'],token=sample['tagToken'],tags='Sample，自定义,Sample')
            tagged=session([('itemTags',edit)])[0]['result']
            classic=session([('classic',{})])[0]['result']
            target=next(r for r in tagged['items'] if r['id']==sample['id'])
            restored=next(r for r in classic['assets'] if r['asset_uuid']==sample['id'])
            check(target['tags']==restored['tags']==['Sample','自定义'] and not target['tagsPending']
                  and target['name']==sample['name'] and target['places']==sample['places'],
                  'per-item tags survive a host restart and appear in the classic view')
            check(all(not r['tags'] for r in tagged['items'] if r['id']!=sample['id']),
                  'fresh import keeps inherited tags out of the custom filter')
            location,values=next(iter(updated['result']['external']['files'].items()))
            request=json.dumps(dict(item=location,version=values['version'],local=False)).encode()+b'\n'
            output=subprocess.check_output(prefix+['-f',base/'readonly.sb',py,'-IBS',res/'readonly_host.py','stream'],
                                          cwd=profile,env=env,input=request+struct.pack('>QI',8,64),timeout=30)
            n=struct.unpack('>I',output[:4])[0]
            hello=json.loads(output[4:n+4])
            check(hello['ready'] and hello['hashedBytes']==0 and output[8+n:]==blob[8:72],
                  'packaged reader exact byte range with no full reread for stable media')
            command=prefix+['-f',base/'share.sb',py,'-IBS',res/'frame_share.py','127.0.0.1']
            status=json.loads(subprocess.check_output(command,env=env,cwd=profile,input=b'',timeout=12))
            check(status['running'] and status['local_url'].startswith('http://127.0.0.1:'),'packaged share starts on loopback and exits on EOF')
            check(stats==run(tool,copy),'sealed input still verifies byte for byte')
        finally:
            if profile.exists():shutil.rmtree(profile)

if __name__=='__main__':
    os.umask(0o077)
    app,copy=map(Path,sys.argv[1:])
    for p in (app,copy):
        if p.resolve()!=p or not p.is_relative_to('/private/tmp') or not p.is_dir():raise SystemExit('local staging paths only')
    if app.name!='Mora.app' or not (copy/'capture.json').is_file():raise SystemExit('use a prepared release and sealed copy')
    verified(app,copy)
