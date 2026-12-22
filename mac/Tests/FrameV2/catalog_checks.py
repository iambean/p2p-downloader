"""Exercise the bundled catalog and Fetch handoff with generated files only."""
from pathlib import Path
import os,sys,tempfile,unittest,subprocess,json,shutil
MAC=Path(__file__).resolve().parents[2]
RES=MAC/'.build/FrameTests/FrameTests.app/Contents/Resources'
if not (RES/'Samples').is_dir() or (RES/'MORA_FRAME_V2').exists():
    raise RuntimeError('Build the window test runner before running the catalog checks')
sys.path.insert(0,str(RES))
from frame.v2.store import Catalog
from frame.v2.service import Service
from frame.v2.volumes import VolumeError

class StudioTest(unittest.TestCase):
    def setUp(self):
        t=tempfile.TemporaryDirectory(dir='/private/tmp',prefix='frame-studio-test-')
        self.addCleanup(t.cleanup)
        self.root=Path(t.name)
        self.addCleanup(lambda: getattr(self,'s',None) and self.s.close())

    def test_no_drive_is_read_only(self):
        c=Catalog(self.root/'cold',lambda:[])
        try:
            with c.db:
                c.db.execute("insert into media(id,fields,kind) values('demo','{}','video')")
            with self.assertRaisesRegex(VolumeError,'no-writable-volume'):
                Service(c).dispatch('favorite',dict(id='demo',selected=True))
        finally:c.close()


    def open(self):
        from frame.v2.studio import Studio
        self.s=Studio(self.root)
        self.runop=lambda method,**kwargs:self.s.dispatch(method,kwargs)
        self.snap=lambda:self.runop('snapshot')
        self.disk=self.root/'volumes'/'Local'
        self.other=self.root/'volumes'/'Travel'
    def clip(self,path,color='blue',duration=1):
        path.parent.mkdir(parents=True,exist_ok=True)
        subprocess.run(['ffmpeg','-v','error','-nostdin','-f','lavfi','-i',f'color={color}:s=160x96:d={duration}','-c:v','libx264','-an',str(path)],check=True)
        return path

    def scan(self,slot='Local',folder='',**extra):
        result=self.runop('scan',slot=slot,scope=folder,authorize=True,**extra)
        while result['state']=='running':
            result=self.runop('step')
        return result
    def test_scan_authorized_files_only(self):
        self.open()
        self.assertEqual(self.snap()['items'],[])
        path=self.clip(self.disk/'电影'/'新片.mp4')
        original=path.read_bytes()
        other=self.clip(self.disk/'其他'/'不要收录.mp4')
        (path.parent/'hidden.mp4').symlink_to(other)
        (path.parent/'.skip.mp4').write_bytes(original)
        (path.parent/'later.part.mp4').write_bytes(original)
        (path.parent/'photo.jpg').write_bytes(b'test')
        with self.assertRaises(VolumeError):self.runop('scan',slot='Local',scope='电影')
        result=self.scan(folder='电影')
        self.assertEqual(result['added'],1)
        item,=self.snap()['items']
        self.assertTrue(item['cover'] and item['width']==160)
        self.assertEqual(self.scan(folder='电影')['unchanged'],1)
        self.assertEqual(path.read_bytes(),original)


    def test_scan_resume_and_move(self):
        self.open()
        path=self.clip(self.disk/'data'/'01.mp4')
        self.clip(self.disk/'data'/'02.mp4','red')
        self.runop('scan',slot='Local',scope='data',authorize=True)
        self.runop('step')
        self.runop('scanControl',action='pause')
        self.assertEqual(self.runop('step')['done'],1)
        self.assertEqual(self.runop('scanControl',action='cancel')['state'],'cancelled')
        self.assertEqual(len(self.snap()['items']),1)
        self.runop('scanControl',action='retry')
        self.assertEqual(self.runop('step')['state'],'complete')
        first=next(i for i in self.snap()['items'] if i['name']=='01')
        path.rename(path.with_name('03.mp4'))
        self.assertEqual(self.scan(folder='data')['moved'],1)
        moved=next(i for i in self.snap()['items'] if i['id']==first['id'])
        self.assertEqual(moved['places'][0]['relative'],'data/03.mp4')
        self.assertEqual(len(self.snap()['items']),2)


    def test_fetch_single_idempotent_job(self):
        self.open()
        self.clip(self.disk/'incoming'/'download.mp4')
        self.clip(self.disk/'incoming'/'private.mp4')
        self.scan(folder=self.make_empty())
        event=dict(slot='Local',relative='incoming/download.mp4',task='ticket',index=1,
            title='海岸记录',sources=[dict(platform='x',page='https://x.com/demo/status/55',post_author={'handle':'demo','id':'1'})])
        self.runop('completed',**event)
        self.s.close();self.open()
        self.runop('completed',**event)
        row,=self.snap()['items']
        self.assertEqual((row['name'],row['sources'][0]['label']),('海岸记录','@demo'))
        with self.assertRaises(VolumeError):self.runop('completed',**dict(event,relative='incoming/private.mp4'))

    def make_empty(self):
        (self.disk/'empty').mkdir(exist_ok=True)
        return 'empty'


    def test_compact_sync_offline_cancel_and_rebuild(self):
        self.open()
        self.clip(self.disk/'ocean.mp4')
        self.clip(self.disk/'secret.mp4','red')
        self.scan()
        self.scan('Travel')
        item=next(i for i in self.snap()['items'] if i['name']=='ocean')
        self.runop('favorite',id=item['id'],selected=True)
        group=self.runop('category',action='new',name='自然',type='collection')
        self.runop('membership',id=item['id'],group=group['id'],selected=True)
        self.runop('device',slot='Travel',action='offline')
        self.runop('favorite',id=item['id'],selected=False)
        self.runop('category',id=group['id'],action='rename',name='自然纪录')
        self.runop('device',slot='Local',action='offline')
        with self.assertRaises(VolumeError): self.runop('favorite',id=item['id'],selected=True)
        self.runop('device',slot='Travel',action='connect')
        self.s.close();shutil.rmtree(self.root/'cache')
        self.open()
        snap=self.snap()
        only,=snap['items']
        self.assertFalse(only['favorite'])
        self.assertEqual(only['name'],'ocean')
        self.assertEqual(snap['studio']['groups'][0]['name'],'自然纪录')
        self.assertFalse(only['cover'])
        self.assertNotIn('secret.mp4',str(snap))
        self.runop('device',slot='Local',action='connect')
        self.assertEqual(len(self.snap()['items']),2)


    def test_multi_location_edit_remove_rescan(self):
        self.open()
        a=self.clip(self.disk/'01.mp4')
        b=self.other/'other.mp4';shutil.copyfile(a,b)
        self.scan()
        orig,=self.snap()['items']
        self.runop('favorite',id=orig['id'],selected=True)
        self.runop('edit',id=orig['id'],title='海岸线',work='自然',tags='海岸, 水',web='https://example.org/1',credit='资料')
        self.scan('Travel')
        twin=next(i for i in self.snap()['items'] if i['id']!=orig['id'])
        self.assertTrue(twin['related'])
        self.runop('link',id=twin['id'],source=orig['id'],version=orig['places'][0]['version'])
        self.s.close();shutil.rmtree(self.root/'cache');self.open()
        one,=self.snap()['items']
        self.assertTrue(one['favorite'] and len(one['places'])==2 and one['name']=='海岸线')
        self.assertEqual(one['tags'],['海岸','水'])
        self.assertEqual(one['credit'],'资料')
        with self.assertRaises(VolumeError):self.runop('remove',entries=[dict(id=one['id'])])
        self.runop('device',slot='Travel',action='offline')
        report=self.runop('remove',entries=[dict(id=one['id'],all=True)],confirm=True)
        self.assertEqual((report['removed'],len(report['failed'])),(1,1))
        self.runop('device',slot='Travel',action='connect')
        one,=self.snap()['items']
        self.assertTrue(one['favorite'])
        self.assertEqual(len(one['places']),1)
        self.runop('remove',entries=[dict(id=one['id'],location=one['places'][0]['id'])],confirm=True)
        self.s.close();self.open()
        self.assertEqual(self.snap()['items'],[])
        self.assertTrue(a.is_file() and b.is_file())
        self.scan('Travel')
        new,=self.snap()['items']
        self.assertNotEqual(new['id'],one['id'])
        self.assertFalse(new['favorite'])
        self.assertNotEqual(new['name'],'海岸线')


    def test_read_bound_location_and_stale_position(self):
        from frame.v2.playback import MediaInput
        self.open()
        path=self.clip(self.disk/'a.mp4')
        self.scan()
        place=self.snap()['items'][0]['places'][0]
        req=dict(item=place['id'],version=place['version'],local=True)
        with MediaInput(self.root,req) as video:
            self.assertEqual(video.read(0,16),path.read_bytes()[:16])
            self.assertEqual(video.hashed,0)
        old=path.read_bytes()
        path.write_bytes(old[::-1])
        with self.assertRaises(VolumeError):MediaInput(self.root,req)


    def test_studio_feed_and_readonly(self):
        self.open()
        self.clip(self.disk/'f.mp4')
        self.scan()
        s=self.snap()
        item=s['items'][0];p=item['places'][0]
        self.assertIn(p['id'],s['external']['local']['files'])
        self.runop('device',slot='Local',action='readonly')
        with self.assertRaises(VolumeError):self.runop('favorite',id=item['id'],selected=True)
        self.assertEqual(self.snap()['items'][0]['places'][0]['status'],'available')
        self.runop('device',slot='Local',action='offline')
        self.assertNotIn(p['id'],self.snap()['external']['local']['files'])
        self.assertEqual(self.snap()['items'][0]['places'][0]['status'],'offline')


    def test_cache_reconstruction_and_offline_clipping(self):
        self.open()
        self.clip(self.disk/'clip.mp4')
        self.scan()
        row=self.snap()['items'][0]
        self.runop('edit',id=row['id'],title='标题',work='合集',tags='示例')
        self.runop('favorite',id=row['id'],selected=True)
        self.runop('recordProgress',version=row['places'][0]['version'],seconds=0.35)
        after=self.runop('clearCache',confirm=True)['items'][0]
        self.assertEqual((after['name'],after['favorite'],after['places'][0]['progress']),('标题',True,0))
        self.runop('device',slot='Local',action='offline')
        self.assertFalse(self.runop('clearCache',confirm=True)['items'])
        self.runop('device',slot='Local',action='connect')
        self.assertEqual(self.snap()['items'][0]['name'],'标题')


    def test_ai_grants_metadata_and_model_restrictions(self):
        self.open();self.clip(self.disk/'tide S01E02.mp4');self.scan()
        item=self.snap()['items'][0];ids=[item['id']]
        with self.assertRaises(VolumeError):self.runop('aiStart',ids=ids,level=1)
        calls=[]
        def model(cfg,request):
            calls.append(request)
            if request.get('probe')=='image':
                import base64
                rgb=subprocess.run(['ffmpeg','-v','error','-i','-','-vf','scale=1:1','-pix_fmt','rgb24','-f','rawvideo','-'],
                    input=base64.b64decode(request['images'][0]),capture_output=True,check=True).stdout
                return dict(title='yellow' if min(rgb[0],rgb[1])>180 else ('red','green','blue')[rgb.index(max(rgb))])
            return dict(title='海岸',tags=['风景'],reason='示例',episode=2)
        self.s.inference=model
        self.runop('aiSetup',provider='deepseek',enabled=True,model='local-test',vision=True,auto=False,budget=5,confirmed=True)
        self.runop('aiStart',ids=ids,level=1)
        self.runop('aiStep')
        self.assertEqual(set(calls[-1]),{'name','folder','title','duration','rule'})
        with self.assertRaises(VolumeError):self.runop('aiStart',ids=ids,level=3)
        approval=self.runop('aiPreview',ids=ids,level=3)
        with self.assertRaises(VolumeError):self.runop('aiStart',ids=ids,level=4,grant=approval['grant'])
        approval=self.runop('aiPreview',ids=ids,level=3)
        self.runop('aiStart',ids=ids,level=3,grant=approval['grant'])
        self.runop('aiStep')
        self.assertEqual(len(calls[-1]['images']),1)
        self.assertNotIn('transcript',calls[-1])
        with self.assertRaises(VolumeError):self.runop('aiStart',ids=ids,level=3,grant=approval['grant'])
        self.assertNotIn(str(self.root),json.dumps(calls))


    def test_ai_manual_priority_and_grant_invalidation(self):
        self.open()
        self.clip(self.disk/'海岸 S01E02.mp4')
        self.scan()
        item=self.snap()['items'][0];ids=[item['id']]
        self.runop('aiSetup',provider='offline',enabled=True,auto=True,confirmed=True)
        grant=self.runop('aiPreview',ids=ids,level=3)
        self.runop('edit',id=ids[0],title='手工',work='原合集',tags='自然')
        with self.assertRaisesRegex(VolumeError,'consent'):
            self.runop('aiStart',ids=ids,level=3,grant=grant['grant'])
        self.runop('aiStart',ids=ids,level=2)
        self.runop('aiStep')
        self.runop('aiReview',id=ids[0],action='accept')
        self.assertEqual(self.snap()['items'][0]['name'],'手工')
        self.assertEqual(self.snap()['items'][0]['tags'],['自然'])


    def test_provider_envelope(self):
        from frame.v2.provider import request_data,parse_reply
        for provider in ('deepseek','kimi','bailian','custom','local'):
            cfg=dict(provider=provider,model='mock',endpoint='http://127.0.0.1:8899/v1' if provider=='local' else 'https://example.org/v1')
            url,payload=request_data(cfg,dict(name='demo',images=['AAAA']))
            self.assertEqual(url.path,'/v1/chat/completions')
            self.assertEqual(payload['messages'][1]['content'][1]['type'],'image_url')
        with self.assertRaises(ValueError):request_data(dict(provider='custom',model='x',endpoint='http://example.org'),{})
        self.assertEqual(parse_reply('{"title":"abc","extra":"ignored"}'),{'title':'abc'})


    def test_autotag_retry_undo_and_budget(self):
        self.open()
        self.clip(self.disk/'日落.mp4')
        self.clip(self.disk/'海岸.mp4','red')
        calls=[]
        def model(cfg,request):
            if 'probe' in request:return {'title':'ok'}
            calls.append(request['name'])
            if len(calls)==1:raise VolumeError('offline')
            return dict(title='推荐片名',tags=['自然'],reason='样例')
        self.s.inference=model
        self.runop('aiSetup',provider='bailian',enabled=True,model='test',auto=True,budget=1,confirmed=True)
        self.scan()
        self.assertEqual(self.runop('aiStep')['done'],1)
        self.assertEqual(self.runop('aiStep')['state'],'budget')
        self.runop('aiControl',action='extend',budget=3,confirmed=True)
        self.assertEqual(self.runop('aiStep')['state'],'partial')
        self.runop('aiControl',action='retry')
        self.assertEqual(self.runop('aiStep')['state'],'complete')
        self.assertEqual(len(calls),3)
        row=self.snap()['items'][0]
        self.runop('aiReview',id=row['id'],action='accept')
        self.assertTrue(any(r['name']=='推荐片名' for r in self.snap()['items']))
        self.runop('aiReview',id=row['id'],action='undo')
        self.assertFalse(any(r['name']=='推荐片名' for r in self.snap()['items']))
        self.scan()
        self.assertEqual(len(calls),3)


    def test_cloud_presentation_only(self):
        self.open()
        self.s.resources=RES
        rows=self.runop('cloudView')['items']
        self.assertTrue(rows and rows[0]['kind']=='video')
        self.assertTrue(self.runop('covers',ids=[rows[0]['id']])[rows[0]['id']].startswith('data:image/jpeg'))
        self.assertFalse(self.snap()['items'])


    def test_async_inference_cannot_overwrite_or_block(self):
        self.open(); self.clip(self.disk/'movie.mp4'); self.scan()
        rec=self.snap()['items'][0]; ids=[rec['id']]
        self.s.inference=lambda c,p: {'title':'ok'}
        self.s.async_inference=True
        self.runop('aiSetup',provider='local',enabled=True,model='mock',budget=10,confirmed=True)
        self.runop('aiStart',ids=ids,level=2)
        self.assertEqual(self.runop('aiStep')['done'],0)
        token=self.s.outbox['ticket']
        self.runop('favorite',id=ids[0],selected=True)
        self.runop('aiControl',action='cancel')
        self.runop('aiFinish',ticket=token,result={'title':'过期结果'})
        self.assertTrue(self.snap()['items'][0]['favorite'])
        self.assertFalse(self.snap()['items'][0]['analysis'])
        self.runop('aiStart',ids=ids,level=1)
        self.runop('aiStep')
        tok=self.s.outbox['ticket']
        self.runop('edit',id=ids[0],title='手工',work='',tags='')
        self.assertEqual(self.runop('aiFinish',ticket=tok,result={'title':'旧片名'})['state'],'partial')
        self.assertEqual(self.snap()['items'][0]['name'],'手工')

    def test_text_only_rejects_visual_payload(self):
        self.open();self.clip(self.disk/'v.mp4');self.scan()
        self.s.inference=lambda c,p: {'title':'ok'}
        self.runop('aiSetup',provider='custom',enabled=True,budget=1,confirmed=True)
        with self.assertRaisesRegex(VolumeError,'vision'):
            self.runop('aiPreview',level=3,ids=[self.snap()['items'][0]['id']])


    def test_fetch_production_envelope_in_isolation(self):
        from unittest.mock import patch
        import shlex
        sys.path.insert(1,str(RES/'p2p'))
        import frame_archive
        self.open()
        self.scan(folder=self.make_empty())
        done=self.clip(self.disk/'done'/'01.mp4')
        more=self.clip(done.parent/'02.mp4','red')
        tmp=self.clip(done.parent/'03.part.mp4')
        self.clip(done.parent/'untouched.mp4')
        task=dict(status='complete',id='Y1',backend='youtube',video_id='test55',source='https://www.youtube.com/watch?v=test55',
                  uploader='海洋频道',playlistID='sea',playlistTitle='海洋',playlistIndex=3,
                  completedFiles=[dict(path=str(f)) for f in [done,more,tmp]])
        bridge=RES/'fetch.py'
        environ=dict(FRAME_V2_LAB=str(self.root),MORA_FRAME_ROOT=str(RES),
                     MORA_FRAME_ARCHIVE_COMMAND=shlex.join([sys.executable,'-IBS',str(bridge)]))
        with patch.dict(os.environ,environ):
            result=frame_archive.archive_task_files(task,self.root/'fetch')
            self.assertEqual([r['ok'] for r in result['items']],[True,True,False],result)
            task['completedFiles']=task['completedFiles'][:2]
            more_results=frame_archive.archive_task_files(task,self.root/'fetch',retry=True)
            self.assertTrue(all(r['idempotent'] and r['asset_uuid'] for r in more_results['items']))
            rows=self.snap()['items']
            self.assertEqual(len(rows),2)
            self.assertEqual(rows[0]['sources'][0]['lists'][0]['index'],3)
            done.unlink();self.clip(done,'white')
            self.assertFalse(frame_archive.archive_task_files(task,self.root/'fetch',retry=True)['items'][0]['ok'])


    def test_deleted_location_stays_deleted_on_fallback(self):
        self.open()
        file=self.clip(self.disk/'only-movie.mp4')
        self.scan()
        row=self.snap()['items'][0]
        self.runop('favorite',id=row['id'],selected=True)
        self.runop('remove',entries=[dict(id=row['id'],all=True)],confirm=True)
        folder=self.disk/'.frame-meta/v2'
        self.assertFalse(list((folder/'posters').glob('*.jpg')))
        gen=self.s.volumes.manifest('Local')['generation']
        (folder/(str(gen)+'.json')).write_text('bad')
        for index in (0,1):
            ref=folder/('SHARED.'+str(index))
            if ref.exists():self.assertNotIn('only-movie',ref.read_text())
        after=self.runop('clearCache',confirm=True)
        self.assertFalse(after['items'])
        self.assertTrue(file.exists())
        self.assertEqual(self.scan()['added'],1)
        self.assertNotEqual(self.snap()['items'][0]['id'],row['id'])

    def test_manual_version_has_own_technical_metadata_and_progress(self):
        self.open()
        self.clip(self.disk/'海岸 S01E01.mp4','blue')
        self.scan()
        old=self.snap()['items'][0];id=old['id']
        self.runop('recordProgress',version=old['places'][0]['version'],seconds=0.35)
        self.clip(self.other/'海岸 S01E01 4K.mp4','green',duration=3)
        self.scan('Travel')
        second=next(r for r in self.snap()['items'] if r['id']!=id)
        self.assertEqual(second['related'][0]['kind'],'edition')
        p=dict(id=second['id'],source=id,version=old['places'][0]['version'])
        with self.assertRaises(VolumeError):self.runop('link',**p)
        self.runop('link',**p,edition=True)
        only,=self.snap()['items']
        self.assertEqual(only['id'],id)
        self.assertEqual(len({x['version'] for x in only['places']}),2)
        self.assertEqual([x['progress'] for x in only['places']],[0.35,0])
        self.assertEqual([x['technical']['duration_seconds'] for x in only['places']],[1,3])

    def test_rescan_quarantines_replacement(self):
        self.open()
        path=self.clip(self.disk/'01.mp4')
        self.scan()
        a=path.read_bytes();b=bytearray(a);b[-1]^=1;path.write_bytes(b)
        self.assertEqual(self.scan()['failed'][0]['reason'],'content-changed')
        self.assertEqual(self.snap()['items'][0]['places'][0]['status'],'conflict')
        path.write_bytes(a)
        self.assertEqual(self.scan()['changed'],1)
        self.assertEqual(self.snap()['items'][0]['places'][0]['status'],'available')


    def test_manual_pick_authorizes_only_one_path(self):
        self.open()
        old=self.clip(self.disk/'a'/'file.mp4')
        self.scan(folder='a')
        row=self.snap()['items'][0]
        new=self.disk/'b'/'new.mp4';new.parent.mkdir();old.rename(new)
        self.clip(new.parent/'ignore.mp4','red')
        params=dict(id=row['id'],location=row['places'][0]['id'],slot='Local',relative='b/new.mp4',authorize=True)
        with self.assertRaises(VolumeError):self.runop('locateFile',**dict(params,relative='b/ignore.mp4'))
        self.runop('locateFile',**params)
        record,=self.runop('clearCache',confirm=True)['items']
        self.assertEqual(record['id'],row['id'])
        self.assertEqual(record['places'][0]['previous'],['a/file.mp4'])
        self.assertEqual(self.s.volumes.manifest('Local')['scopes'],['a'])

    def test_reconstruct_fresh_machine_from_two_disks(self):
        from frame.v2.studio import Studio
        self.open()
        self.clip(self.disk/'blue.mp4');self.clip(self.other/'red.mp4','red')
        self.scan();self.scan('Travel')
        ids={r['name']:r['id'] for r in self.snap()['items']}
        self.runop('favorite',id=ids['blue'],selected=True)
        self.runop('edit',id=ids['red'],title='山中日记',series='山中',episode=3,season=2,work='',tags='自然')
        with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='frame-studio-test-') as root:
            target=Path(root)
            fresh=Studio(target)
            try:
                for slot,source in [('Travel',self.other),('Local',self.disk)]:
                    shutil.copytree(source,target/'volumes'/slot,dirs_exist_ok=True)
                    snap=fresh.device(dict(slot=slot,action='attach',join=True,authorize=True))
                    self.assertEqual(next(i for i in snap['items'] if i['name']=='山中日记')['episode'],3)
                    fav,=[r for r in snap['items'] if r['favorite']]
                    self.assertEqual(fav['id'],ids['blue'])
                    self.assertEqual(bool(fav.get('stub')),slot=='Travel')
                    self.assertFalse(snap['studio']['saved'])
                with self.assertRaises(VolumeError):fresh.device(dict(slot='Travel',action='takeover'))
                updated=fresh.device(dict(slot='Travel',action='takeover',confirm=True))
                self.assertEqual(updated['studio']['saved'],['Travel'])
            finally:fresh.close()

    def register_many(self,n):
        from copy import deepcopy
        from frame.v2.sandbox import uid
        self.open()
        path=self.clip(self.other/'001.mp4')
        self.scan('Travel')
        doc=self.s.volumes.manifest('Travel')
        sample=doc['assets'][0]
        for i in range(2,n+1):
            r=deepcopy(sample)
            name=f'{i:03}.mp4'
            r.update(location_id=uid(),item_id=uid(),version_id=uid(),relative_path=name)
            r['fields']['name']=name
            file=self.other/name
            shutil.copyfile(path,file)
            from frame.v2.volumes import stamp
            r['fingerprint']=list(stamp(file))
            doc['assets'].append(r)
        self.s.volumes.commit('Travel',doc)
        return [r['item_id'] for r in doc['assets']]

    def test_thousand_mounted_records(self):
        import time
        self.register_many(1000)
        self.runop('device',slot='Travel',action='offline')
        start=time.perf_counter()
        snap=self.runop('device',slot='Travel',action='connect')
        duration=time.perf_counter()-start
        print(f'Mount 1000 devices/records in {duration:.3f}s',flush=True)
        self.assertEqual(snap['external']['count'],1000)
        self.assertLess(duration,3.0)

    def test_automatic_limit_before_101(self):
        ids=self.register_many(101); self.snap()
        calls=[]
        def model(c,r):
            if 'probe' not in r:calls.append(r['name'])
            return {'title':'Sample'}
        self.s.inference=model
        self.runop('aiSetup',provider='local',model='mock',budget=120,enabled=True,confirmed=True)
        self.runop('aiStart',ids=ids,level=1)
        self.runop('aiControl',action='pause');self.runop('aiStep')
        self.assertFalse(calls)
        self.runop('aiControl',action='resume')
        for i in range(100):self.runop('aiStep')
        self.assertEqual(self.runop('aiStep')['state'],'limit')
        self.assertEqual(len(calls),100)
        self.runop('aiControl',action='continue')
        self.assertEqual(self.runop('aiStep')['state'],'complete')
        self.assertEqual(len(calls),101)


    def test_l4_local_audio_and_subtitle(self):
        self.open()
        w=self.root/'tmp'
        phrase='This is a short video about the ocean, the moon, and a small boat on the water.'
        subprocess.run(['/usr/bin/say','-v','Samantha','-o',str(w/'story.aiff'),phrase],check=True)
        (w/'line.srt').write_text('1\n00:00:00,000 --> 00:00:02,000\nMoon and ocean\n')
        subprocess.run(['ffmpeg','-nostdin','-loglevel','error','-f','lavfi','-i','color=blue:s=320x180:d=6',
            '-i',str(w/'story.aiff'),'-i',str(w/'line.srt'),'-c:v','libx264','-c:a','aac','-c:s','mov_text',
            str(self.disk/'story.mp4')],check=True)
        self.scan()
        item=self.snap()['items'][0]
        self.runop('aiSetup',provider='offline',enabled=True,confirmed=True)
        text=self.runop('aiPreview',level=4,ids=[item['id']])['items'][0]
        self.assertIn('Moon and ocean',text['subtitles'])
        self.assertEqual(len(text['images']),3)
        self.assertIn('ocean',text['transcript'].lower())
        self.assertNotIn(phrase,json.dumps(self.snap()))


    def test_provider_in_its_own_sandbox_and_loopback_only(self):
        from http.server import HTTPServer,BaseHTTPRequestHandler
        from threading import Thread
        requests=[]
        class Handler(BaseHTTPRequestHandler):
            def log_message(self,*args):pass
            def do_POST(self):
                requests.append(json.loads(self.rfile.read(int(self.headers['Content-Length']))))
                answer=json.dumps({'choices':[{'message':{'content':'{"title":"ok","tags":["sun"]}'}}]}).encode()
                self.send_response(200);self.send_header('Content-length',str(len(answer)));self.end_headers()
                self.wfile.write(answer)
        http=HTTPServer(('127.0.0.1',0),Handler)
        self.addCleanup(http.server_close)
        thread=Thread(target=http.serve_forever,daemon=True)
        thread.start();self.addCleanup(http.shutdown)
        profile=RES/'provider.sb'
        script=RES/'frame/v2/provider.py'
        cfg=dict(provider='local',model='tiny',endpoint='http://127.0.0.1:'+str(http.server_port)+'/v1')
        body=json.dumps({'config':cfg,'evidence':{'probe':'text'},'sessionKey':''})
        out=subprocess.run(['/usr/bin/sandbox-exec','-D','HOMEBASE='+str(Path.home()),'-D','TEMP='+str(self.root),
             '-D','SCRIPT='+str(script),'-f',str(profile),sys.executable,'-IBS',str(script)],input=body,
             text=True,capture_output=True,timeout=6,cwd=self.root,env=dict(HOME=str(self.root),TMPDIR=str(self.root),PATH='/opt/homebrew/bin:/usr/bin:/bin'))
        self.assertEqual(out.returncode,0,out.stderr)
        self.assertEqual(json.loads(out.stdout)['title'],'ok')
        self.assertEqual(len(requests),1)
        self.assertNotIn('file',json.dumps(requests))


    def test_three_episodes_secondary_copy_and_shared_personal_data(self):
        self.open()
        a=self.clip(self.disk/'2.mp4')
        self.clip(self.disk/'1.mp4','white')
        self.scan()
        two=next(r for r in self.snap()['items'] if r['name']=='2')
        self.runop('favorite',id=two['id'],selected=True)
        self.clip(self.other/'3.mp4','red')
        shutil.copyfile(a,self.other/'2-copy.mp4')
        self.runop('device',slot='Local',action='offline')
        self.scan('Travel')
        duplicate=next(r for r in self.snap()['items'] if r['name']=='2-copy')
        self.runop('link',id=duplicate['id'],source=two['id'],version=two['places'][0]['version'])
        bundle=self.runop('category',action='new',type='collection',name='季一')
        for row in self.snap()['items']:
            self.runop('membership',group=bundle['id'],id=row['id'],order=int(row['name']),selected=True)
        self.runop('device',slot='Local',action='connect')
        self.runop('device',slot='Travel',action='offline')
        self.runop('category',action='rename',id=bundle['id'],name='春日')
        self.runop('favorite',id=two['id'],selected=False)
        rows=self.runop('device',slot='Travel',action='connect')['items']
        self.assertEqual(len(rows),3)
        self.assertEqual(sorted(r['membership'][bundle['id']] for r in rows),[1,2,3])
        self.assertFalse(any(r['favorite'] for r in rows))
        self.assertEqual(sum(len(r['places']) for r in rows),4)
        self.assertEqual(self.snap()['studio']['groups'][0]['name'],'春日')

    def test_source_playlist_manual_edit_and_clear(self):
        self.open()
        self.clip(self.disk/'listing.mp4')
        self.scan(folder=self.make_empty())
        src=[dict(platform='youtube',media_id='video',channel_name='演示',source_url='https://www.youtube.com/watch?v=video',
                  lists=[dict(id='list1',title='专题一',index=7),dict(id='list2',title='专题二',index=2)])]
        self.runop('completed',slot='Local',relative='listing.mp4',task='yt',sources=src)
        row=self.snap()['items'][0]
        args=dict(id=row['id'],title='标题',series='纪录',season=1,episode=3,work='作品',tags='旅行')
        self.runop('edit',web='https://x.com/demo/status/7',**args)
        updated=self.snap()['items'][0]
        self.assertEqual(len(updated['sources']),2)
        self.runop('edit',web='',**args)
        refreshed=self.runop('clearCache',confirm=True)['items'][0]
        one,=refreshed['sources']
        self.assertEqual([a['index'] for a in one['lists']],[7,2])
        self.assertEqual((refreshed['episode'],refreshed['work'],refreshed['series']),(3,'作品','纪录'))

    def test_fork_requires_explicit_resolution(self):
        self.open()
        self.scan();self.scan('Travel')
        group=self.runop('category',action='new',type='category',name='旧名')
        self.runop('device',slot='Travel',action='offline')
        self.runop('category',action='rename',name='新名 A',id=group['id'])
        self.runop('device',slot='Local',action='offline')
        self.runop('clearCache',confirm=True)
        self.runop('device',slot='Travel',action='connect')
        self.runop('category',action='rename',name='新名 B',id=group['id'])
        data=self.runop('device',slot='Local',action='connect')
        conflict,=data['studio']['conflicts']
        self.assertEqual({v['value']['name'] for v in conflict['choices']},{'新名 A','新名 B'})
        choice=next(v for v in conflict['choices'] if v['value']['name']=='新名 A')
        self.runop('resolveConflict',key=conflict['key'],choice=choice['id'])
        self.assertFalse(self.snap()['studio']['conflicts'])
        self.assertEqual(self.snap()['studio']['groups'][0]['name'],'新名 A')

    def test_confident_autofill_then_undo(self):
        self.open()
        original=self.clip(self.disk/'source.part.mp4')
        subprocess.run(['ffmpeg','-nostdin','-loglevel','error','-i',str(original),'-c','copy','-metadata',
                     'title=Sample S01E02',str(self.disk/'Sample S01E02.mp4')],check=True)
        self.runop('aiSetup',provider='offline',enabled=True,confirmed=True,auto=True)
        self.scan()
        self.assertEqual(self.runop('aiStep')['applied'],1)
        rec,=self.snap()['items']
        self.assertEqual(rec['episode'],2)
        self.runop('aiReview',id=rec['id'],action='undo')
        self.assertFalse(self.snap()['items'][0]['episode'])
        self.scan();self.assertEqual(self.snap()['items'][0]['analysis']['state'],'rejected')


    def test_rejected_content_and_siblings_are_never_followed(self):
        self.open()
        self.clip(self.disk/'allowed'/'movie.mp4')
        folder=self.disk/'allowed'
        (folder/'odd.wmv').write_bytes(b'unknown')
        (folder/'jump.mp4').write_text('#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nmovie.mp4\n#EXT-X-ENDLIST')
        far=self.clip(self.disk/'neighbor'/'movie.mp4','red')
        os.link(far,folder/'indirect.mp4')
        task=self.scan(folder='allowed')
        self.assertEqual([r['name'] for r in self.snap()['items']],['movie'])
        self.assertEqual(task['skipped'][0]['relative'],'allowed/odd.wmv')
        self.assertEqual({x['relative'] for x in task['failed']},{'allowed/indirect.mp4','allowed/jump.mp4'})

    def test_folder_permission_interrupt(self):
        self.open()
        self.clip(self.disk/'folder'/'a.mp4')
        second=self.clip(self.disk/'folder'/'b.mp4','green')
        self.runop('scan',slot='Local',scope='folder',authorize=True)
        self.assertEqual(self.runop('step')['added'],1)
        second.chmod(0)
        self.assertEqual(self.runop('step')['state'],'partial')
        self.assertEqual(len(self.snap()['items']),1)
        second.chmod(0o600)
        self.runop('scanControl',action='retry')
        self.assertEqual(self.runop('step')['state'],'complete')
        self.assertEqual(len(self.snap()['items']),2)


    def test_seven_containers_and_audio_only(self):
        self.open()
        for ext in ('mp4','m4v','mov','mkv','webm','avi','ts'):
            codec='libvpx-vp9' if ext=='webm' else 'mpeg4' if ext=='avi' else 'libx264'
            subprocess.run(['ffmpeg','-v','error','-nostdin','-f','lavfi','-i','testsrc2=s=160x96:rate=12:duration=1',
                 '-c:v',codec,'-an',str(self.disk/('Sample.'+ext))],check=True)
        subprocess.run(['ffmpeg','-v','error','-nostdin','-f','lavfi','-i','sine=frequency=1000:duration=1',
                 '-c:a','aac',str(self.disk/'audio-only.mp4')],check=True)
        task=self.scan()
        self.assertEqual(task['added'],7,task)
        self.assertEqual(len(task['failed']),1,task)
        self.assertEqual(task['failed'][0]['reason'],'no-video')
        self.assertTrue(all(i['width']==160 and i['height']==96 and i['cover'] for i in self.snap()['items']))


    def test_removed_delivery_cannot_be_resurrected_by_replay(self):
        self.open();self.scan()
        self.clip(self.disk/'final.mp4')
        handoff=dict(slot='Local',relative='final.mp4',task='same')
        first=self.runop('completed',**handoff)
        self.runop('remove',entries=[dict(id=first['item_id'],all=True)],confirm=True)
        with self.assertRaisesRegex(VolumeError,'removed-delivery'):
            self.runop('completed',**handoff)
        self.assertFalse(self.snap()['items'])
        self.assertEqual(self.scan()['added'],1)
        self.assertNotEqual(self.snap()['items'][0]['id'],first['item_id'])

    def test_move_ambiguous_after_partial_scan(self):
        self.open()
        old=self.clip(self.disk/'move'/'original.mp4')
        self.scan(folder='move')
        new=old.with_name('1.mp4');old.rename(new)
        shutil.copyfile(new,new.with_name('2.mp4'))
        result=self.scan(folder='move')
        self.assertEqual(result['moved'],0)
        self.assertEqual(len(self.snap()['items']),3)
        self.assertEqual(len([r for r in self.snap()['items'] if r['related']]),2)


if __name__=='__main__':
    unittest.main(verbosity=2)
