'use strict';
// A projection of Mora's existing archive response. Keep the original asset IDs for all native actions.
window.installFrameClient = function installFrameClient() {
 const host=el('frameView'),root=host.attachShadow({mode:'open'});
 root.append(el('frameTemplate').content.cloneNode(true));
 const body=root.querySelector('.clientBody');
 let catalog,assets=new Map(),last=null,revision=0;
 const selectionIDs=new Set();
 const by=id=>root.getElementById(id);
 const value=x=>typeof x==='string'?x.trim():typeof x==='number'?String(x):'';
 const array=x=>Array.isArray(x)?x:[];
 function sourcesFor(a){
   const path=array(a.browse_path||a.metadata?.browse_path),found=new Map();
   const isX=path[0]?.id==='x.com';
   let rows=array(a.sources);
   if(!rows.length)rows=array(a.metadata?.sources);
   if(!rows.length&&(isX||a.metadata?.channel))rows=[{}];
   for(const src of rows){
     if(!src||typeof src!=='object')continue;
     let url;
     const page=value(src.source_url||src.page);
     try{url=new URL(page)}catch{}
     const provider=value(src.platform||a.metadata?.channel||src.provider).toLowerCase();
     const domain=url?.hostname.toLowerCase()||'';
     const yt=/(^|\.)youtube\.com$|^youtu\.be$/.test(domain)||/(^|:)youtube(\.com)?$/.test(provider);
     const x=/(^|\.)(x|twitter)\.com$/.test(domain)||['twitter','x','x.com','mora:x'].includes(provider)||provider.startsWith('fxtwitter')||isX;
     const platform=yt?'youtube':x?'x':'other';
     const author=src.post_author||src.author||{};
     const handle=value(author.handle||src.handle||url?.pathname.match(/^\/([a-z0-9_]{1,30})\/status\/\d+/i)?.[1]).replace(/^@/,'');
     const name=value(src.channel_name||src.uploader||author.name);
     const channel=value(src.channel_id||author.id);
     const label=yt?(name||handle||'频道未记录'):x?(handle?'@'+handle:value(path[1]?.title_zh||path[1]?.title)||name||'作者未记录'):name||domain;
     const ref=x&&!yt&&isX?value(path[1]?.id):'';
     const creatorKey=yt||x?platform+':'+(ref|| (channel?'id:'+channel:'name:'+label.toLowerCase())):'';
     const lists=[];
     if(yt){
       for(const list of [src,...array(src.lists)]){
         if(!list)continue;
         const id=value(list.playlist_id||list.list_id||(list!==src&&list.id));
         const title=value(list.playlist_title||(list!==src&&list.title));
         if(!id&&!title)continue;
         const n=Number(list.playlist_index||list.index);
         lists.push({key:'yt-list:'+(id||'unlinked:'+a.asset_uuid),title:title||id,index:Number.isInteger(n)&&n>0?n:null});
       }
     }
     const record={platform,page,name,handle,label,creatorKey,lists};
     found.set(JSON.stringify(record),record);
   }
   return [...found.values()];
 }
 function project(snapshot){
   assets=new Map(snapshot.assets.map(a=>[a.asset_uuid,a]));
   const series=new Map(snapshot.series.map(r=>[r.series_uuid,r]));
   const drives=new Map(snapshot.volumes.map(d=>[d.volume_id,{id:d.volume_id,label:d.label||d.volume_id,
     kind:d.kind||'external',status:d.online?'connected':'offline'}]));
   const rows=[];
   for(const a of assets.values()){
     const meta=a.metadata||{},tech={...meta.technical,...a.technical},file={...meta.file,...a.file};
     const group=series.get(a.series_uuid);
     const stamp=meta.timestamps||{};
     const volume=a.volume_id||a.location?.volume_id||'unknown';
     const legacy=!!a.legacy_pending;
     const kind=mediaPlaybackKind(a),online=mediaIsOnline(a);
     const status=online?'available':({permission_denied:'denied',missing:'missing',conflict:'conflict'})[a.status]||'offline';
     if(!drives.has(volume))drives.set(volume,{id:volume,label:a.volume_label||'未登记磁盘',kind:legacy?'legacy':'external',status:online?'connected':'offline'});
     const path=array(a.browse_path).filter(node=>node?.title);
     const folder=path.length&&path[0].id!=='x.com'?path.map(node=>node.title_zh||node.title).join(' / '):'';
     const date=value(a.archived_at||stamp.archived_at||stamp.downloaded_at||a.updated_at||a.created_at);
     rows.push({id:a.asset_uuid,name:mediaTitle(a),original:a.title,serials:librarySerials(a),legacy,kind,date,added:date,
       favorite:a.is_favorite===true,cover:!!kind||!!a.thumbnail||!!meta.legacy_frame?.thumbnail_cached,
       tags:[...new Set([...assetTags(a),...cleanTags(group?.tags)])],sources:sourcesFor(a),
       work:explicitWorkTitle(a,group)||folder,seriesKey:a.series_uuid,series:a.series_title||group?.title,
       episode:a.episode_number,season:a.season_number,track:a.sequence_number,seconds:tech.duration_seconds,width:tech.width,height:tech.height,
       places:[{id:a.asset_uuid,relative:a.relative_path||a.location?.relative_path||file.name||'',
                volume,bytes:file.bytes,status,bound:online}]});
   }
   const candidates=snapshot.candidates.map(c=>({id:c.candidate_id,volume:c.volume_id,title:mediaTitle(c),relative:c.relative_path||''}));
   return {items:rows,drives:[...drives.values()],candidates,revision:++revision,session:'mora',notices:[]};
 }
 const valid=id=>assets.has(id)&&!assets.get(id).legacy_pending;
 function edit(ids){
   const rows=ids.filter(valid).map(id=>assets.get(id));
   if(rows.length&&!busy)beginEdit(rows);
 }
 function syncSelection(){
   for(const id of selectionIDs)if(!valid(id))selectionIDs.delete(id);
   const count=selectionIDs.size;
   by('editChosen').disabled=!count;
   by('editChosen').textContent='整理所选（'+count+'）';
 }
 function setupSelection(){
   const choose=by('chooseRows'),bulk=by('batch');
   choose.onclick=()=>{
     bulk.hidden=!bulk.hidden;
     choose.textContent=bulk.hidden?'选择':'完成';
     body.classList.toggle('choosing',!bulk.hidden);
     if(bulk.hidden)selectionIDs.clear();
     catalog.render(false,catalog.selectedAnchor());
   };
   by('editChosen').onclick=()=>edit([...selectionIDs]);
   by('choosePage').onclick=()=>{
     const boxes=[...by('results').querySelectorAll('input[data-check]')];
     const on=boxes.some(b=>!b.checked);
     for(const b of boxes){
       b.checked=on;
       if(on)selectionIDs.add(b.dataset.check);else selectionIDs.delete(b.dataset.check);
     }
     syncSelection();
   };
   by('results').addEventListener('change',e=>{
     const id=e.target.dataset.check;if(!id)return;
     if(e.target.checked)selectionIDs.add(id);else selectionIDs.delete(id);
     syncSelection();
   });
 }
 const hooks={
   body,
   coverBatchLimit:6, // MoraArchiveCatalog.desktop_posters limits native requests to six IDs.
   ready(api){catalog=api},
   request(method,p){
     if(method==='covers')return rpc('media_posters',{asset_uuids:p.ids.filter(id=>assets.has(id))});
     if(method==='revealMedia')return rpc('revealLibraryFile',{id:p.id});
     return Promise.reject(new Error('Unsupported library action'));
   },
   afterRender(rows){
     for(const node of by('results').children){
       const id=node.dataset.item,a=assets.get(id);
       if(!a)continue;
       if(isMediaImage(a)){
         const button=node.querySelector('.hit[data-play]');
         if(button){button.setAttribute('aria-label','预览 '+mediaTitle(a));button.draggable=false;node.querySelector('.playMark')?.remove()}
       }
       if(!by('batch').hidden&&valid(id)){
         const box=document.createElement('input');
         box.type='checkbox';box.className='pick';box.dataset.check=id;box.checked=selectionIDs.has(id);
         box.setAttribute('aria-label','选择 '+mediaTitle(a));
         node.prepend(box);
       }
     }
     syncSelection();
   },
   details(row){
     if(row?.candidate){rpc('openSourceManager').catch(e=>notice(String(e)));return}
     if(row)showMediaDetails(row.id);
   },
   star(id){
     const a=assets.get(id);if(!a||busy)return;
     return operation(async()=>{
       await rpc('set_favorite',{asset_uuid:id,selected:a.is_favorite!==true});
       await refresh();
     });
   },
   play(entries){
     const first=assets.get(entries[0]?.id);
     if(!first||!mediaIsOnline(first)||busy)return;
     if(isMediaImage(first))return playLibraryItem(first.asset_uuid);
     const rows=entries.map(x=>assets.get(x.id)).filter(a=>a&&mediaIsOnline(a)&&!isMediaImage(a)).slice(0,250);
     if(rows.length)return operation(async()=>{await rpc('openSequence',{ids:rows.map(a=>a.asset_uuid),titles:rows.map(mediaTitle)})});
   },
   menu(button,action,row,p){
     const image=row.kind==='image';
     if(action==='append'||action==='resume')button.hidden=true;
     if(action==='edit')button.hidden=!valid(row.id);
     if(action==='play')button.textContent=image?'预览':'播放';
     if(action==='sequence'&&image)button.hidden=true;
     if(action==='details')button.textContent=row.candidate?'前往片源管理':'详情';
     if(action==='copy-image')button.hidden=!image||!p;
   },
   action(action,row){
     if(action==='edit'){edit([row.id]);return true}
     if(action==='copy-image'){operation(()=>rpc('copyLibraryImage',{id:row.id}).then(()=>'图片已复制'));return true}
     return false;
   },
   drag(e,id){
     const ids=selectionIDs.has(id)?[...selectionIDs]:[id];
     const rows=ids.map(k=>assets.get(k)).filter(r=>r&&canDragForPlayback(r));
     if(!rows.length){e.preventDefault();return}
     beginLibraryDrag(e,rows);
   },
   privacy(){previewBlurToggle.click()},
   refresh(){operation(async()=>{await refresh()})}
 };
 mountFrameCatalog(root,hooks);
 setupSelection();
 by('presence').querySelector('[data-presence=in]').textContent='在线';
 by('presence').querySelector('[data-presence=out]').textContent='离线';
 function blur(hidden){
   body.classList.toggle('protected',hidden);
   by('privacy').setAttribute('aria-pressed',String(hidden));
   by('privacy').innerHTML=catalog.icon(hidden?'eye':'show');
 }
 function show(which,tab,snapshot){
   const active=which==='v2'&&tab==='media';
   host.hidden=!active;
   document.body.classList.toggle('liveFrame',active);
   const entries={v2:'Frame V2',media:t('经典片库','Classic library'),cloud:t('云盘','Cloud')};
   const markup=Object.entries(entries).map(([id,name])=>'<button data-tab="'+id+'" aria-current="'+(which===id)+'">'+name+'</button>').join('')+
     '<span class="clientSpace"></span>'+button('catalog-review',t('AI 整理','AI review'))+
     button('open-source-manager',t('片源管理','Sources'))+button('open-settings',t('设置…','Settings…'),'library');
   const nav=el('tabs');
   if(nav.dataset.clientView!==which){nav.innerHTML=markup;nav.dataset.clientView=which}
   if(!active){catalog.closeMediaMenu();return}
   if(!snapshot)return;
   if(last!==snapshot){
     catalog.apply(project(snapshot));last=snapshot;
   }
 }
 return {show,blur,volume:catalog.selectVolume,invalidatePosters(){catalog.cache.clear();catalog.render(false,catalog.selectedAnchor())}};
};
