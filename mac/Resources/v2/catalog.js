'use strict';
// Mora hosts this document directly. The classic embedding tests supply a shadow root.
const client=typeof frameClientHooks==='undefined'?null:frameClientHooks;
const by=id=>document.getElementById(id);
const icons={
 plus:'M12 5v14M5 12h14',
 info:'M22 12a10 10 0 1 0-20 0 10 10 0 0 0 20 0M12 11v6M12 7v.6',
 play:'M8 4v16l12-8Z',
 drive:'M4 3h16l2 11v6H2v-6L4 3Zm-2 11h20m-5 3h2m-14 0h1',
 sidebar:'M3 4h18v16H3zM9 4v16',
 star:'m12 2 3 6.4 7 1-5 5 1.2 7-6.2-3.3-6.2 3.3 1.2-7-5-5 7-1Z',
 grid:'M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z',
 list:'M8 6h13M8 12h13M8 18h13M3 6h1M3 12h1M3 18h1',
 back:'m15 5-7 7 7 7',forward:'m9 5 7 7-7 7',down:'m5 9 7 7 7-7',close:'m6 6 12 12M6 18 18 6',
 eye:'M2 2l20 20M4 7c-1 1-2 3-3 5 3 5 7 7 11 7 2 0 3 0 5-1m3-3 3-3c-3-5-7-7-11-7L9 5m0 5a3 3 0 0 0 5 5',
 show:'M1 12Q12-3 23 12 12 27 1 12ZM15 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0',
 refresh:'M21 10A9 9 0 1 0 20 16M21 4v6h-6',pen:'m14 6 4 4m-14 6 13-13 4 4-13 13H4Z',
 inbox:'M3 13 6 4h12l3 9v7H3zm0 0h5l1 3h6l1-3h5',
 clock:'M21 12a9 9 0 1 0-18 0 9 9 0 0 0 18 0M12 6v6l4 2',
 film:'M3 4h18v16H3zM7 4v16m10-16v16M3 9h4m-4 6h4m10-6h4m-4 6h4',
 folder:'M2 5h8l2 3h10v12H2Z',source:'M10 14l4-4m-6 2-3 3a4 4 0 0 0 5 5l3-3m-3-10 3-3a4 4 0 0 1 6 6l-3 3'
};
function icon(k){return '<svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="'+icons[k]+'"/></svg>'}
function esc(x){return String(x??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]))}
function textLinks(value){
 return String(value??'').split(/(https?:\/\/[^\s<>"“”，。！？、；（）【】]+)/i).map((word,i)=>{
   if(i%2)try{
     const url=new URL(word);
     if(url.hostname&&!url.username&&!url.password)
       return '<span role="link" tabindex="0" data-page-url="'+esc(url.href)+'" title="在浏览器中打开">'+esc(word)+'</span>'
   }catch{}
   return esc(word)
 }).join('')
}
const rpc=client?.request||((method,params={})=>window.webkit.messageHandlers.libraryV2.postMessage({method,params}));
const nameMap={catalogued:'仅资料',metadata:'仅资料',connected:'已连接',offline:'离线',invalid:'档案异常',conflict:'需核对',denied:'无权限',missing:'文件缺失',historical:'历史位置',available:'可播放',unavailable:'读取失败',verified:'可播放'};
const isHere=x=>['metadata','available','verified','connected'].includes(x);
const tone=x=>isHere(x)?'on':(['invalid','conflict','denied','missing'].includes(x)?'warning':'');
function size(n){
 if(!Number.isFinite(n)||n<1)return '';
 const power=Math.min(4,Math.floor(Math.log(n)/Math.log(1024)));
 return (n/1024**power).toFixed(power?1:0)+' '+['B','KiB','MiB','GiB','TiB'][power]
}
function time(n){
 if(!Number.isFinite(n)||n<0)return '';
 const t=Math.round(n),pad=x=>String(x).padStart(2,'0');
 return (t>=3600?Math.floor(t/3600)+':':'')+pad(Math.floor(t/60)%60)+':'+pad(t%60)
}
const sort=new Intl.Collator('zh-CN',{numeric:true,sensitivity:'base'});
const view={scope:'all',disk:'',presence:'all',tags:new Set(),resolution:'',page:1,size:20,layout:'grid',open:new Set(['sources','drives','works'])};
let db=null,items=new Map(),drives=new Map(),buckets=new Map(),matches=[],selected=null;
let currentPage=[],photoWaiting=false,polling=false,queued=false;
const cache=new Map(),toLoad=new Set();
let dismiss;
function notice(msg){
 const target=by('toast');
 if(document.querySelector('dialog[open]'))document.querySelectorAll('dialog[open]').item(document.querySelectorAll('dialog[open]').length-1).append(target);
 else (client?.body||document.body).append(target);
 target.textContent=msg;target.hidden=false;clearTimeout(dismiss);dismiss=setTimeout(()=>target.hidden=true,3500)
}
const err=()=>notice(client?'操作未完成，请刷新片库后重试。':'操作未完成，请刷新片库后重试。');
const rowKey=(prefix,id)=>prefix+':'+String(id??'');
function group(key,title,parent='',order=0){
 if(!buckets.has(key))buckets.set(key,{key,title,parent,order,ids:new Set()});
 return buckets.get(key)
}
function add(key,title,r,parent='',order=0){group(key,title,parent,order).ids.add(r.id)}
function currentBucket(){return buckets.get(view.scope)}
function driveHint(d){
 const prefix=d.status==='catalogued'?'登记盘名':d.status==='connected'?'访达盘名':'上次盘名';
 return [d.title,d.systemName&&d.kind!=='local'?prefix+' '+d.systemName:'',nameMap[d.status],
         d.codeState==='reserved'?'盘号已预留':d.codeState==='conflict'?'请在片源管理中解决盘号冲突':''].filter(Boolean).join(' · ')
}
function rebuild(){
 items=new Map(db.items.map(r=>[r.id,r]));drives=new Map(db.drives.map(d=>[d.id,d]));
 buckets=new Map();
 group('all','全部媒体');group('stars','我的收藏');group('recent','最近添加');group('copies','多处记录');group('inbox',db.studio?'待整理':'待收录');
 for(const [key,title]of [['x','X.com'],['youtube','YouTube'],['other','其他来源'],['unknown','来源未记录']])group(key,title,'sources');
 for(const d of db.drives){
   d.title=d.kind==='legacy'?d.label+' · 旧库':d.label;
   group(rowKey('vol',d.id),d.title,'drives')
 }
 const tags=new Set(),works=new Set();
 for(const r of db.items){
   add('all','全部媒体',r);if(r.favorite)add('stars','我的收藏',r);
   if(r.places.length>1)add('copies','多处记录',r);
   if(!r.legacy)add('recent','最近添加',r);
   for(const p of r.places)add(rowKey('vol',p.volume),drives.get(p.volume)?.title||'磁盘',r,'drives');
   if(!r.sources.length)add('unknown','来源未记录',r,'sources');
   for(const src of r.sources){
     add(src.platform,src.platform,r,'sources');
     if(src.creatorKey){
       if(src.platform==='youtube'){
         add('yt-channel','频道',r,'youtube',1);
         add(src.creatorKey,src.label,r,'yt-channel')
       }else add(src.creatorKey,src.label,r,'x')
     }
     for(const ls of src.lists||[]){
       add('yt-lists','播放列表',r,'youtube',2);
       add(ls.key,ls.title,r,'yt-lists')
     }
   }
   for(const tag of r.tags)tags.add(tag);
   const key=r.work?rowKey('work',r.work):r.seriesKey?rowKey('series',r.seriesKey):'';
   if(key){
     const title=r.work||r.series;works.add(title);
     add(key,title,r,'works');
     if(r.work&&r.seriesKey)add(rowKey('series',JSON.stringify([r.work,r.seriesKey])),r.series||r.work,r,key)
   }
   if(r.legacyBBC??(r.tags.some(x=>x.toUpperCase()==='BBC')&&r.tags.includes('纪录片')))add('smart-bbc','BBC 纪录片',r,'works',-1);
   r.search=[r.name,r.original,r.work,r.series,...(r.serials||[]).flatMap(id=>[id,id.replace('-','')]),...r.tags,...r.sources.flatMap(o=>[o.label,o.name,o.handle,o.page,...(o.lists||[]).map(x=>x.title)]),
     ...r.places.flatMap(p=>[p.relative,drives.get(p.volume)?.title,drives.get(p.volume)?.systemName])].filter(Boolean).join(' ').toLowerCase()
 }
 if(client){
   const available=group('availableNow','当前可播放'),history=group('oldItems','旧库记录');
   for(const r of db.items){
     // Global navigation counts stay global when a disk filter is active.
     if(r.places.some(p=>p.bound&&p.status==='available'))available.ids.add(r.id);
     if(r.legacy)history.ids.add(r.id);
     for(const tag of r.tags)add(rowKey('tag',tag),tag,r,'mine');
   }
 }
 if(db.studio)StudioUI.categories();
 for(const r of db.candidates){
   const c={...r,id:'inbox:'+r.id,candidate:true,name:r.title,places:[{volume:r.volume,relative:r.relative,bytes:r.bytes,status:drives.get(r.volume)?.status||'offline'}],tags:[],sources:[],
     search:[r.title,r.relative,drives.get(r.volume)?.title,drives.get(r.volume)?.systemName].join(' ').toLowerCase()};
   items.set(c.id,c);if(db.studio?.personal||db.workspace)add('past','历史候选',c);else add('inbox','待收录',c)
 }
 if(!buckets.has(view.scope))view.scope='all';
 if(!drives.has(view.disk))view.disk='';
 for(const t of view.tags)if(!tags.has(t))view.tags.delete(t);
 const choices=by('tagChoices'),ordered=[...tags].sort(sort.compare),key=JSON.stringify(ordered);
 if(choices.dataset.options!==key){
   choices.dataset.options=key;
   choices.innerHTML=ordered.map(t=>'<label><input type="checkbox" value="'+esc(t)+'"><span>'+esc(t)+'</span></label>').join('')||'<p>暂无自定义标签。右键单片或打开详情即可添加。</p>'
 }
 if(view.resolution&&!db.items.some(r=>r.places.some(p=>FrameQuality.matches(qualityOf(r,p),view.resolution))))view.resolution='';
 by('knownWorks').innerHTML=[...works].map(t=>'<option value="'+esc(t)+'"></option>').join('');
 drawTree()
}
function dot(state){return '<span class="dot"></span>'}
function drawTree(){
 let html='';
 const branch=(key,title,n,cls,prefix,expandable)=>{
   const active=key===view.scope && !(key==='all'&&view.disk);
   const flag=active?' aria-current="page"':'';
   const ex=expandable?' aria-expanded="'+view.open.has(key)+'"':'';
   const end=expandable?'<button class="toggle" data-fold="'+esc(key)+'" aria-label="'+(view.open.has(key)?'收起':'展开')+' '+esc(title)+'"'+ex+'>'+icon(view.open.has(key)?'down':'forward')+'</button>':'';
   const main='<button data-go="'+esc(key)+'" class="'+cls+'" title="'+esc(title)+'"'+flag+'>'+prefix+'<span class="label">'+esc(title)+'</span><span class="num">'+n+'</span></button>';
   return expandable?'<div class="branch">'+main+end+'</div>':main
 };
 for(const [key,sym]of [['all','grid'],['stars','star'],['recent','clock'],['copies','drive'],['inbox','inbox']]){
   const g=group(key);
   if(!(client&&key==='copies'&&!g.ids.size))html+=branch(key,g.title,g.ids.size,'',icon(sym),!!db.studio&&key==='inbox')
   if(key==='copies'&&db.engine)html+='<button id="checkDuplicates" aria-haspopup="dialog">'+icon('source')+'<span class="label">重复检查</span></button>'
 }
 if(client){
   for(const [key,symbol] of [['availableNow','play'],['oldItems','folder']]){
     const bucket=group(key);
     if(key==='availableNow'||bucket.ids.size)html+=branch(key,bucket.title,bucket.ids.size,'',icon(symbol),false);
   }
 }
 if(db.studio)html+=StudioUI.nav(branch);
 const childMap=new Map();
 for(const g of buckets.values()){
   if(!childMap.has(g.parent))childMap.set(g.parent,[]);
   childMap.get(g.parent).push(g)
 }
 function tree(parent,level=0){
   const rows=childMap.get(parent)||[];
   if(parent!=='sources')rows.sort((a,b)=>a.order-b.order||sort.compare(a.title,b.title));
   if(parent==='drives')rows.sort((a,b)=>{
     const first=drives.get(a.key.slice(4)),second=drives.get(b.key.slice(4));
     return Number(second?.kind==='local')-Number(first?.kind==='local')||sort.compare(first?.code||a.title,second?.code||b.title)
   });
   for(const g of rows){
     if(g.parent==='drives'){
       if(!g.ids.size)continue;
       const d=drives.get(g.key.slice(4));
       const attr=view.disk===d.id?' aria-current="page"':'';
       if(d.canAlias)html+='<div class="driveEntry">'
       html+='<button class="'+tone(d.status)+'" data-volume="'+esc(d.id)+'"'+attr+' title="'+esc(driveHint(d))+'">'+dot(d.status)+'<span class="label">'+esc(d.title)+'</span><span class="num">'+g.ids.size+'</span></button>';
       if(d.canAlias)html+='<button class="drivePen" data-drive-alias="'+esc(d.id)+'" title="设置别名" aria-label="设置 '+esc(d.title)+' 的别名">'+icon('pen')+'</button></div>'
       continue
     }
     if(g.parent==='sources'&&g.key==='other'&&!g.ids.size)continue;
     const children=childMap.get(g.key)||[],canExpand=children.length>0;
     const total=db.studio&&g.parent==='mine'?Array.from(g.ids).filter(id=>livePlace(items.get(id))).length+'/'+g.ids.size:g.ids.size;
     html+=branch(g.key,g.title,total,level>1?'sub':level?'nested':'',level?'':icon(parent==='sources'?'source':'folder'),canExpand);
     if(canExpand&&view.open.has(g.key))tree(g.key,level+1)
   }
 }
 const headers=[['sources','来源'],['drives','存储位置'],['works','作品与合集']];
 if(client&&childMap.has('mine'))headers.splice(1,0,['mine','标签']);
 if(db.studio)headers.splice(1,0,['mine','我的分类']);
 for(const [key,title]of headers){
   html+='<button class="group" data-group="'+key+'" aria-expanded="'+view.open.has(key)+'">'+title+'<span class="arrow">'+icon(view.open.has(key)?'down':'forward')+'</span></button>';
   if(view.open.has(key))tree(key)
 }
 const nav=by('tree'),top=nav.scrollTop;
 if(nav.dataset.last===undefined||html!==navHTML){
   nav.innerHTML=html;navHTML=html;nav.dataset.last='yes';nav.scrollTop=top
 }
}
let navHTML='';
const qualityOf=FrameQuality.classify;
const openFormats=new Set();
function inLocation(p,r){
 return (!view.disk||p.volume===view.disk)&&FrameQuality.matches(qualityOf(r,p),view.resolution)
}
function paintResolutions(counts){
 const menu=by('resolutionMenu'),trigger=by('resolution'),selected=view.resolution;
 const count=key=>(counts.get(key)||0).toLocaleString('en-US');
 const label=FrameQuality.label(selected)
 by('resolutionLabel').textContent=FrameQuality.label(selected,true);
 trigger.classList.toggle('used',!!selected);
 trigger.setAttribute('aria-label','按清晰度筛选，'+label+'，'+count(selected)+' 项');
 trigger.title=selected?label+' · '+count(selected)+' 项':'选择整档清晰度，或点箭头按画幅筛选';
 const signature=JSON.stringify([selected,...counts]);
 if(menu.dataset.signature===signature)return;
 const top=menu.scrollTop;
 function choice(key,child=false){
   const info=FrameQuality.option(key),badge=info.portrait?'<span class="portrait">竖屏</span>':'';
   return '<button type="button" role="menuitemradio" tabindex="-1" id="size-'+(key||'any')+'" data-size="'+key+'" aria-checked="'+(selected===key)+'" aria-label="'+esc(FrameQuality.label(key))+'，'+count(key)+' 项">'+
     '<span>'+esc(child?info.shape:info.label)+'</span>'+badge+'<span class="total">'+count(key)+'</span></button>'
 }
 menu.innerHTML=FrameQuality.groups(counts,selected).map(({key,label,section,children},i,options)=>{
   const divider=i&&section!==options[i-1].section?'<div role="separator"></div>':'';
   let toggle='',nested=''
   if(children.length){
     if(selected!==key&&FrameQuality.parent(selected)===key)openFormats.add(key)
     const open=openFormats.has(key)
     toggle='<button type="button" class="qualityToggle" id="toggle-'+key+'" data-quality="'+key+'" tabindex="-1" role="menuitem" aria-controls="formats-'+key+'" aria-expanded="'+open+'" aria-label="'+label+' 画幅" title="展开或收起画幅">'+icon('forward')+'</button>'
     nested='<div role="group" aria-label="'+label+' 画幅" class="qualityChildren" id="formats-'+key+'"'+(open?'':' hidden')+'>'+children.map(k=>choice(k,true)).join('')+'</div>'
   }
   return divider+'<div class="qualityRow" role="none">'+choice(key)+toggle+'</div>'+nested
 }).join('');
 menu.dataset.signature=signature;
 menu.scrollTop=top
}
function acceptsPresence(row,places){
 if(!places.length)return false;
 if(view.scope==='availableNow'&&!places.some(p=>p.status==='available'))return false;
 if(view.presence==='all')return true;
 const on=db.external&&view.scope!=='inbox'?!!livePlace(row,places):places.some(p=>isHere(p.status));
 return (view.presence==='in')===on
}
// Count titles in the current scope, ignoring only the resolution selection itself.
// A second location of the same size must not inflate a menu entry.
function filterRows(bucket){
 const counts=new Map([['',0]]),results=[];
 for(const id of bucket.ids){
   const row=items.get(id);
   if(query&&!row.search.includes(query))continue;
   if(row.cloud){results.push(row);continue}
   if(view.tags.size&&!row.tags.some(t=>view.tags.has(t)))continue;
   const places=view.disk?row.places.filter(p=>p.volume===view.disk):row.places;
   const groups=new Map([['',places]]);
   for(const place of places){
     const key=qualityOf(row,place),tier=FrameQuality.parent(key);
     // Group eligible locations before counting so multiple copies/cuts count once per tier.
     for(const k of key===tier?[key]:[tier,key]){
       if(!groups.has(k))groups.set(k,[]);
       groups.get(k).push(place)
     }
   }
   for(const [key,locations]of groups){
     if(!acceptsPresence(row,locations))continue;
     counts.set(key,(counts.get(key)||0)+1);
     if(view.resolution===key)results.push(row)
   }
 }
 paintResolutions(counts);
 return results
}
function firstPlace(r){
 return r.places.find(p=>inLocation(p,r)&&isHere(p.status))||r.places.find(p=>inLocation(p,r))||r.places[0]
}
function playlistIndex(r){
 return r.sources.flatMap(s=>s.lists||[]).find(v=>v.key===view.scope)?.index??Number.MAX_SAFE_INTEGER
}
let query='';
// Keep the active browse order across drive events. Explicit navigation or
// filtering chooses a fresh order from the then-connected locations.
const connectedFirst=new Set();
function beginOrder(){
 connectedFirst.clear();
 for(const r of items.values())if(r.places.some(p=>isHere(p.status)))connectedFirst.add(r.id)
}
function compute(){
 query=by('search').value.trim().toLowerCase();
 const g=currentBucket();
 matches=filterRows(g);
 const sequential=['works','yt-lists'].includes(g.parent)||view.scope.startsWith('series:');
 matches.sort((a,b)=>{
    if(db.studio&&view.scope.startsWith('mine:')){
      const key=view.scope.slice(5);
      return (a.membership?.[key]??0)-(b.membership?.[key]??0)||sort.compare(a.name,b.name)
    }
    if(g.parent==='yt-lists')return playlistIndex(a)-playlistIndex(b)||sort.compare(a.name,b.name);
    if(sequential)return (a.season||0)-(b.season||0)||(a.episode||a.track||1e6)-(b.episode||b.track||1e6)||sort.compare(a.name,b.name);
    if(view.scope==='recent')return String(b.added||b.date||'').localeCompare(String(a.added||a.date||''))||sort.compare(a.name,b.name);
    {
        const on=Number(connectedFirst.has(b.id))-Number(connectedFirst.has(a.id));
        if(on)return on
    }
    return String(b.date||'').localeCompare(String(a.date||''))||sort.compare(a.name,b.name)
 })
}
function thumb(r,playable){
 return '<div class="art">'+icon('film')+(r.cover?'<img data-cover="'+esc(r.id)+'" hidden alt="">':'')+
  (playable?'<span class="playMark">'+icon('play')+'</span>':'')+
  (r.seconds?'<span class="time">'+time(r.seconds)+'</span>':'')+'</div>'
}
function card(r){
 if(r.cloud)return StudioUI.cloudCard(r);
 const p=firstPlace(r),count=r.places.length,canPlay=!!livePlace(r);
 const title=esc(r.name),key=esc(r.id);
 const drive=drives.get(p.volume),badge=count>1?count+' 处位置':drive?.codeState==='conflict'?'盘号冲突':drive?.code||drive?.title;
 const detail=[r.sources[0]?.label||r.work||r.series||(drive?.code?drive.alias:drive?.title),r.candidate?(r.decision==='suggested'?'已有建议':'待人工核对'):size(p.bytes)].filter(Boolean);
 if(r.episode)detail.push('第 '+r.episode+' 集');if(r.part)detail.push(r.part);
 if(currentBucket().parent==='yt-lists'&&playlistIndex(r)!==Number.MAX_SAFE_INTEGER)detail.unshift('列表第 '+playlistIndex(r)+' 项');
 const caption=esc(detail.join(' · '));
 return '<article class="card '+tone(p.status)+'" data-item="'+key+'">'+thumb(r,canPlay)+'<div class="info"><h3 title="'+title+'">'+title+'</h3><small title="'+caption+'">'+caption+'</small></div>'+
 '<div class="meta">'+dot(p.status)+'<span class="state">'+(r.legacy?'待迁移':nameMap[p.status])+'</span><span class="badge trim" title="'+esc(count===1&&drive?driveHint(drive):badge)+'">'+esc(badge)+'</span>'+
 (canPlay?'<button class="icon more" title="查看详情" data-detail="'+key+'" aria-label="查看详情 '+title+'">'+icon('info')+'</button>':'')+
 (r.candidate?'':'<button class="icon star" data-star="'+key+'" aria-label="'+(r.favorite?'取消收藏':'收藏')+'" aria-pressed="'+!!r.favorite+'">'+icon('star')+'</button>')+
 '</div><button class="hit" aria-label="'+(canPlay?'播放 ':'查看详情 ')+title+'" '+(canPlay?'draggable="true" data-play':'data-detail')+'="'+key+'"></button></article>'
}
const cacheImage=(id,data)=>{
 if(typeof data!=='string'||!/^data:image\/(jpeg|png|webp);base64,/.test(data))return;
 cache.set(id,data);
 while(cache.size>140)cache.delete(cache.keys().next().value)
};
function loadVisible(){
 const hosts=by('results').querySelectorAll('[data-cover]');
 toLoad.clear();
 for(const img of hosts){
    const key=img.dataset.cover;
    if(cache.has(key)){img.src=cache.get(key);img.hidden=false}
    else toLoad.add(key)
 }
 fetchImages()
}
async function fetchImages(){
 if(photoWaiting)return;photoWaiting=true;
 try{
   while(toLoad.size){
     const ids=[...toLoad].slice(0,client?.coverBatchLimit??10);ids.forEach(i=>toLoad.delete(i));
     const data=await rpc('covers',{ids});
     for(const [k,v] of Object.entries(data))cacheImage(k,v);
     for(const node of by('results').querySelectorAll('[data-cover]')){
       const v=data[node.dataset.cover];if(v){node.src=v;node.hidden=false}
     }
   }
 }catch{toLoad.clear()}finally{photoWaiting=false}
}
function render(reset=false,anchor=null){
 closeMediaMenu();
 const host=by('scroll'),old=host.scrollTop;
 if(reset)beginOrder();
 compute();
 const pages=Math.max(1,Math.ceil(matches.length/view.size));
 if(reset)view.page=1;
 if(anchor){
    const index=matches.findIndex(r=>r.id===anchor.id);
    if(index!==-1)view.page=1+Math.floor(index/view.size);
 }
 view.page=Math.min(pages,Math.max(1,view.page));
 const start=(view.page-1)*view.size;
 currentPage=matches.slice(start,start+view.size);
 by('title').textContent=view.scope==='all'&&view.disk?drives.get(view.disk).title:currentBucket().title;
 by('title').title=by('title').textContent;
 by('count').textContent=matches.length+' 项';
 by('range').textContent=matches.length?(start+1)+'–'+(start+currentPage.length)+' / '+matches.length:'0 项';
 by('page').innerHTML=Array.from({length:pages},(_,i)=>'<option value="'+(i+1)+'">'+(i+1)+' / '+pages+'</option>').join('');
 by('page').value=view.page;
 by('prev').disabled=view.page===1;by('next').disabled=view.page===pages;
 by('tagLabel').textContent=view.tags.size>1?'标签 · '+view.tags.size:([...view.tags][0]||'全部标签');
 by('tag').title=[...view.tags].join('、')||'选择一个或多个标签';
 by('tag').classList.toggle('used',view.tags.size>0);
 by('clearTags').disabled=!view.tags.size;
 for(const input of by('tagChoices').querySelectorAll('input'))input.checked=view.tags.has(input.value);
 by('resolution').disabled=by('tag').disabled=['inbox','past','cloud'].includes(view.scope);
 for(const b of by('presence').children)b.setAttribute('aria-pressed',b.dataset.presence===view.presence);
 for(const b of by('layout').children)b.setAttribute('aria-pressed',b.dataset.mode===view.layout);
 by('results').className=view.layout;
 by('results').innerHTML=currentPage.map(card).join('');
 by('empty').hidden=matches.length>0;
 if(client)client.afterRender(currentPage,matches,view);
 if(db.studio)StudioUI.afterRender();
 if(!matches.length){
   let msg='可以调整标签、清晰度或播放状态。';
   if(view.scope==='youtube'&&!currentBucket().ids.size)msg=client?'收录 YouTube 视频后，可以按频道和播放列表浏览。':'收录 YouTube 视频后，可以按频道和播放列表浏览。';
   else if(view.disk&&view.presence==='in'&&!isHere(drives.get(view.disk).status))msg='当前磁盘未接入。选择“全部”仍可查看缓存。';
   else if(view.scope==='stars'&&!currentBucket().ids.size)msg='点击媒体右下角的星标即可加入收藏。';
   if(window.moraNativeSources&&view.scope==='availableNow'&&!currentBucket().ids.size){
     by('empty').innerHTML='<h3>当前没有可播放的文件</h3><p>接回已登记的磁盘，或选择原片所在目录并扫描。</p><button id="pickHere">选择目录…</button>'
     by('pickHere').onclick=()=>{StudioUI.sources();by('picker').click()}
   }else if(db.workspace&&view.scope==='availableNow'&&!currentBucket().ids.size){
     by('empty').innerHTML='<h3>还没有接入模拟盘的视频</h3><p>工作版已载入历史资料和封面，真实硬盘保持隔离。<br>可以先用本机生成的样片体验扫描、播放和整理。</p><div class="stActions"><button class="primary" id="scanSamplesHere">生成并扫描样片</button><button id="pickHere">选择模拟盘目录</button></div>'
     by('scanSamplesHere').onclick=()=>{StudioUI.sources();by('demoSeed').click()}
     by('pickHere').onclick=()=>StudioUI.sources()
   }else by('empty').innerHTML='<h3>暂无匹配条目</h3><p>'+msg+'</p>'
 }
 host.scrollTop=reset?0:old;
 if(anchor){
    const node=[...by('results').children].find(n=>n.dataset.item===anchor.id);
    if(node)host.scrollTop+=node.getBoundingClientRect().top-anchor.y
 }
 loadVisible()
}


function selectedAnchor(){
 const edge=by('scroll').getBoundingClientRect().top;
 const node=[...by('results').children].find(n=>n.getBoundingClientRect().bottom>edge);
 return node&&{id:node.dataset.item,y:node.getBoundingClientRect().top}
}
function focusSnapshot(){
 const target=document.activeElement;
 if(!target||target===document.body)return null;
 if(target.id)return '#'+CSS.escape(target.id);
 for(const key of ['go','volume','group','fold','star','detail','play','visit'])if(target.dataset[key]!==undefined)
    return '[data-'+key+'="'+CSS.escape(target.dataset[key])+'"]';
 return null
}
function restoreFocus(f){
 if(f&&!by('editor')?.open)document.querySelector(f)?.focus({preventScroll:true})
}
function statusRows(){
 const rows=[...drives.values()].sort((a,b)=>Number(isHere(b.status))-Number(isHere(a.status))||sort.compare(a.title,b.title));
 return rows.map(d=>{
   const n=buckets.get(rowKey('vol',d.id))?.ids.size||0,scopes=d.scopes?.length||0;
   const tag=d.kind==='legacy'?'旧库待迁移':scopes?scopes+' 个登记目录':'未登记扫描目录';
   return '<div class="drive '+tone(d.status)+'">'+dot(d.status)+'<div><strong>'+esc(d.title)+'</strong><small>'+n+' 项 · '+tag+'</small></div><b>'+nameMap[d.status]+'</b>'+
    '<button data-visit="'+esc(d.id)+'" '+(n?'':'disabled')+'>查看</button></div>'
 }).join('')
}
function paintDrives(){
 const pos=by('driveList').scrollTop;
 by('driveList').innerHTML=statusRows();by('driveList').scrollTop=pos;
 by('warnings').textContent=db.notices.join(' · ');
 by('plug').textContent=db.copyAttached?'模拟断开':'模拟接入';
 by('connectionText').textContent=db.copyAttached?'断开后仍可看缓存，保留位置与收藏。':'接回时按磁盘编号核对，不按盘名合并。';
 by('driveHelp').textContent=db.external?'只读播放已登记的本机和 外接磁盘 视频。其他位置保留缓存。此处不会弹出磁盘。':'此窗口只管理独立副本。模拟断开不会弹出真实硬盘，接入时只读取已有档案。';
 by('plug').parentElement.hidden=!!db.external||!db.preview
}
function toggleStarLabel(r){
 by('detailStar').setAttribute('aria-pressed',String(r.favorite));
 by('detailStar').textContent=r.favorite?'取消收藏':'加入收藏'
}
function placeRows(r){
 paintPlayer(r);
 by('locations').innerHTML=r.places.map(p=>{
   const d=drives.get(p.volume),name=d?.title||'磁盘';
   const status=r.legacy?'待接盘迁移':r.places.length>1&&p.status==='offline'?'离线待核验':nameMap[p.status];
   const system=d?.systemName&&d.codeState?'<small>'+esc((d.status==='connected'?'访达盘名':d.status==='catalogued'?'登记盘名':'上次盘名')+' '+d.systemName)+'</small>':''
   return '<div class="location '+tone(p.status)+'">'+dot(p.status)+'<div><strong>'+esc(name)+'</strong>'+system+'<small>'+esc(p.relative)+'</small></div><b>'+esc(status)+'</b></div>'
 }).join('')
}
function facts(r){
 const out=[];
 const add=(key,val)=>{if(val!==undefined&&val!==null&&val!=='')out.push('<dt>'+esc(key)+'</dt><dd>'+textLinks(val)+'</dd>')};
 if(r.serials?.length)add('片库编号',r.serials.join('\n'));
 if(r.places.length>1)add('位置说明','多处记录不代表已有多份可用备份。未接入的位置须接盘核对。');
 if(r.titleConflict)add('标题差异','不同盘的标题存在差异，保留原记录与本机编辑。');
 if(r.candidate)add('审核状态',r.decision==='suggested'?'已有建议 · 待确认':'待人工核对');
 if(r.original&&r.original!==r.name)add('原始标题',r.original);
 if(!r.sources.length)add('来源','未记录');
 for(const src of r.sources){
   add('来源',[{x:'X.com',youtube:'YouTube',other:'其他'}[src.platform],src.label].filter(Boolean).join(' · '));
   add('原始链接',src.page);
   for(const p of src.lists)add('播放列表',p.title+(p.index?' · 第 '+p.index+' 项':''))
 }
 if(r.summary)add('摘要',r.summary);
 add('作品与合集',r.work);add('系列',r.series);add('分篇',r.part);add('季 / 集',[r.season&&'第 '+r.season+' 季',r.episode&&'第 '+r.episode+' 集'].filter(Boolean).join(' · '));
 add('标签',r.tags.join('、'));
 const picked=(db.studio?StudioUI.detailPlace(r):firstPlace(r))||{},technical=picked.technical||{};
 add('文件大小',size(picked.bytes));add('时长',time(technical.duration_seconds??r.seconds));
 const resume=db.studio?picked.progress:r.places.find(p=>p.progress>0)?.progress;
 if(resume)add('上次进度',time(resume));
 const dims=FrameQuality.dimensions(r,picked);
 if(dims){
   const [width,height]=dims
   const key=qualityOf(r,picked)
   if(!key.includes('x'))add('清晰度',FrameQuality.label(key))
   else if(height>width)add('画幅','竖屏')
   add('实际分辨率',width+' × '+height)
   add('画面比例',(width/height).toFixed(2)+' ∶ 1')
 }
 add('格式',technical.container||r.format);add('归档时间',r.date);
 return out.join('')
}
function showDetails(id){
 if(client)return client.details(items.get(id));
 if(items.get(id)?.cloud){StudioUI.openCloud(items.get(id));return}
 const r=items.get(id);if(!r)return;
 selected=id;
 by('mediaTitle').innerHTML=textLinks(r.name);by('facts').innerHTML=facts(r);
 by('badge').textContent=r.candidate?'待收录 · 副本只供核对':r.legacy?'旧库记录 · 离线缓存':'片库详情 · 资料副本不含原片';
 by('detailActions').hidden=!!r.candidate;
 by('edit').hidden=!!r.legacy;
 placeRows(r);toggleStarLabel(r);
 if(db.studio)StudioUI.details(r);
 const image=by('largeImage');
 // Reserve the cover before the first layout so playback controls stay under the pointer.
 by('large').hidden=!r.cover;image.removeAttribute('src');
 const display=data=>{
   if(selected!==id||!data)return;
   image.src=data
 };
 if(r.cover){
   if(cache.has(id))display(cache.get(id));
   else rpc('covers',{ids:[id]}).then(data=>display(data[id])).catch(()=>{})
 }
 if(!by('detail').open){by('detail').showModal();by('detail').scrollTop=0}
}
function showEdit(){
 const r=items.get(selected);if(!r||r.legacy||r.candidate)return;
 if(db.studio){
  by('editSeries').value=r.series||'';by('editSeason').value=r.season||'';by('editEpisode').value=r.episode||''
 }
 by('editName').value=r.name;by('editWork').value=r.work;by('editTags').value=r.tags.join('，');
 by('editLink').value=r.web||'';by('editCredit').value=r.credit||'';by('editIssue').textContent='';by('editor').showModal()
}
function selectVolume(id){
 if(!drives.has(id))return;
 view.disk=id;view.scope='all';view.presence='all';view.tags.clear();view.resolution='';by('search').value='';
 drawTree();render(true)
}
function activate(key){
 if(!buckets.has(key))return;
 if(['availableNow','past','oldItems'].includes(key)||key==='cloud'||key==='all'||key==='inbox'||key==='stars'||key==='recent'||key==='copies'){view.disk='';view.tags.clear();view.resolution='';view.presence='all'}
 if(view.scope==='all'&&view.disk)view.disk='';
 const before=view.scope;
 if([...buckets.values()].some(b=>b.parent===key)){
   view.open.add(key)
 }
 if(before!==key)by('search').value='';
 view.scope=key;drawTree();render(true)
}
let playerState='stopped',playerPercent=0,playingId=null;
function mapReadOnly(data){
 if(data.studio){StudioUI.mount(data);return}
 if(!data.external)return;
 // WebKit can reuse a single empty array for several fields in a native reply.
 data.notices=[...data.notices];
 const captions=[];
 for(const [name,info] of [['本机',data.external.local],['外接磁盘',data.external]]){
   const target=data.drives.find(d=>d.id===info?.volume)||
      data.drives.find(d=>name==='本机'?d.kind==='local':d.label===name);
   if(!target)continue;
   const active=target.id===info?.volume&&info.state==='connected';
   target.status=target.id===info?.volume?info.state:'unavailable';
   let playable=0;
   for(const row of data.items){
     const file=info?.files?.[row.id];
     for(const place of row.places){
       if(place.volume!==target.id)continue;
       place.status=active?(file?.location===place.id&&file?.version===place.version?file.state:'conflict'):target.status;
       place.bound=true;
       place.local=target.kind==='local';
       if(place.status==='available')playable++
     }
   }
   captions.push(name+' '+(active?playable:nameMap[target.status]||'离线'));
   if(!active&&target.status!=='offline')data.notices.push(name+' 暂不能读取原片，保留资料。');
 }
 by('caption').textContent='只读 · '+captions.join('　');
 by('caption').classList.toggle('live',data.items.some(r=>r.places.some(p=>p.bound&&p.status==='available')));
 by('presence').querySelector('[data-presence=in]').textContent='可播放';
 by('presence').querySelector('[data-presence=out]').textContent='仅资料';
}
function livePlace(row,places=row?.places.filter(p=>inLocation(p,row))){
 if(db?.studio)return StudioUI.place(row,places);
 return places?.find(p=>p.bound&&p.status==='available')
}
const playerBusy=()=>['opening','checking','loading','playing'].includes(playerState);
function resumable(row,p){
 return !!p&&Number.isFinite(p.progress)&&p.progress>0&&p.progress<row.seconds-1
}
// Preserve the interrupted location even if search, sort or page changes.
// Only an explicit click can reopen it. Never substitute another edit or copy.
let interrupted=null;
function recoveryTarget(){
 if(!interrupted)return null;
 const {id,version,volume,location,local}=interrupted;
 const row=items.get(id);
 const p=row?.places.find(p=>p.id===location&&p.volume===volume&&p.version===version&&p.bound&&p.local===local);
 return {row,p,canPlay:interrupted.checked&&p?.status==='available'&&!playerBusy()}
}
function paintRecovery(){
 by('recovery').hidden=!interrupted;
 by('caption').hidden=!!interrupted;
 if(!interrupted)return;
 const {row,p,canPlay}=recoveryTarget();
 const label=drives.get(interrupted.volume)?.title||'原片';
 const available=interrupted.checked&&p?.status==='available';
 const state=interrupted.checked?p?.status:'offline';
 const issue={offline:'已断开',missing:'文件缺失',conflict:'需核对',denied:'无权限',unavailable:'无法读取'};
 const text=label+' '+(available?'已接回':issue[state]||'需核对')+(resumable(row,p)?' · '+time(p.progress):'');
 const target=by('recoverState');
 if(target.textContent!==text)target.textContent=text;
 target.title=text;
 const action=by('recoverPlay');
 action.disabled=!canPlay;
 action.textContent=available&&!resumable(row,p)?'从头播放':'继续播放'
}
if(!client){
window.framePlaybackInterrupted=(id,version,local)=>{
 const location=db?.studio?id:null;
 if(location)id=StudioUI.rowID(id);
 const p=items.get(id)?.places.find(x=>x.bound&&x.version===version&&x.local===local&&(!location||x.id===location));
 if(!p)return;
 interrupted={id,version,volume:p.volume,location:p.id,local,checked:false};
 paintRecovery();
 read(true)
};
by('recoverDismiss').onclick=()=>{interrupted=null;paintRecovery()};
by('recoverPlay').onclick=()=>{
 const target=recoveryTarget();
 if(!target?.canPlay)return;
 const {row,p}=target;
 const entry=queueEntry(row,resumable(row,p)?p.progress:0,p);
 openEntries([entry],true)
};
}
function paintPlayer(row){
 const p=livePlace(row), assigned=row.places.find(x=>x.bound);
 const onSelection=assigned&&(!view.disk||view.disk===assigned.volume);
 by('playback').hidden=!db.external||!!row.candidate;
 if(by('playback').hidden)return;
 const active=playingId===row.id&&playerBusy();
 const failed=playingId===row.id&&['verification-failed','playback-failed','timeout','read-failed'].includes(playerState);
 by('badge').textContent=p?drives.get(p.volume).title+' · 只读播放':row.legacy?'待迁移 · 仅资料':'仅资料 · 当前不可播放';
 by('play').textContent=active?(playerState==='playing'?'停止播放':playerState==='checking'?'取消核验':'取消打开'):'播放原片';
 by('play').disabled=!p&&!active;
 by('resume').hidden=active||!resumable(row,p);
 by('coverPlay').hidden=!p||active;
 by('playState').classList.toggle('failed',failed);
 const msg={opening:'正在打开原片…',checking:'需重新确认文件内容 · '+playerPercent+'%',loading:'正在载入…',playing:'播放中 · 不写回原盘'};
 const issue={catalogued:'此条目只有资料，原片尚未接入。',offline:'请接入原片所在的磁盘。',denied:'未获读取权限，请检查文件访问设置。',missing:'原文件不在登记的位置。',conflict:'文件与登记信息不一致，已暂停播放。',unavailable:'无法访问原片，请检查文件访问设置。'};
 const blocked=db.studio&&!p&&row.places.some(v=>v.status==='available')?'请选择下方的具体版本或可播放位置。':assigned&&!onSelection&&assigned.status==='available'?'当前筛选的位置离线，可切换至 '+drives.get(assigned.volume).title+' 播放。':
     issue[(onSelection?assigned:firstPlace(row))?.status]||'这个位置的原片尚未接入。';
 by('playState').textContent=active?msg[playerState]:failed?'原片读取失败，请检查文件和磁盘。':p?'只读播放，原文件保持不变。':blocked;
}
if(!client)window.framePlayerState=(state,percent,id)=>{
 if(id)playingId=db?.studio?StudioUI.rowID(id):id;
 playerState=state;playerPercent=percent;
 if(state==='playing')interrupted=null;
 paintRecovery();
 if(selected&&items.has(selected))paintPlayer(items.get(selected));
 if(!by('detail').open){
    if(state==='checking')notice('正在重新核对文件 · '+percent+'%');
    if(['verification-failed','playback-failed','timeout','read-failed'].includes(state))notice('无法打开原片，请点详情核对位置与权限。');
    if(state==='playing')by('toast').hidden=true;
 }
};
function queueEntry(row,seconds=0,p=livePlace(row)){
 if(!p)return null;
 return {id:db.studio?p.id:row.id,version:p.version,local:p.local,title:row.name,seconds,ext:p.relative.split('.').pop()}
}
if(!client)window.frameProgress=(version,seconds)=>{
 for(const r of db.items)for(const place of r.places)if(place.version===version)place.progress=seconds;
 if(interrupted?.version===version)paintRecovery();
 if(selected&&by('detail').open)paintPlayer(items.get(selected))
};
async function openEntries(entries,replace){
 if(client)return client.play(entries);
 playingId=db.studio?StudioUI.rowID(entries[0].id):entries[0].id;window.framePlayerState('opening',0);
 try{await rpc('playSGate',{entries,replace})}
 catch{window.framePlayerState('verification-failed',0);read(true)}
}
async function playMedia(id,resume=false,direct=false,sequence=false,replace=false){
 const p=livePlace(items.get(id));
 if(!replace&&!sequence&&playingId===id&&playerBusy()){
   if(!direct){await rpc('stopSGate');return}
   if(playerState!=='playing')return
 }
 if(!p){showDetails(id);return}
 const row=items.get(id),entries=[queueEntry(row,resume?p.progress:0)];
 if(sequence){
   const start=matches.findIndex(r=>r.id===id);
   if(start>=0)for(const r of matches.slice(start+1)){
     const entry=queueEntry(r);
     if(entry)entries.push(entry)
   }
 }else if(!replace&&row.seriesKey&&Number.isInteger(row.episode)){
   const next=new Map();
   for(const item of db.items)if(item.seriesKey===row.seriesKey&&item.season===row.season&&item.episode>row.episode&&livePlace(item)&&!next.has(item.episode))next.set(item.episode,item);
   for(let i=row.episode+1;next.has(i);i++)entries.push(queueEntry(next.get(i)))
 }
 await openEntries(entries,replace||sequence)
}
if(!client){
by('play').onclick=()=>playMedia(selected);
by('resume').onclick=()=>playMedia(selected,true);
by('coverPlay').onclick=()=>playMedia(selected);
}
function apply(data){
 if(!data.items||db&&data.session===db.session&&data.revision<db.revision)return;
 const first=!db,anchor=selectedAnchor(),focus=focusSnapshot();
 const previousScope=view.scope, previousDisk=view.disk, previousTag=view.tags.size, previousSize=view.resolution;
 mapReadOnly(data);db=data;rebuild();render(first,anchor);
 if(!first&&db.studio&&(previousScope!==view.scope||previousDisk!==view.disk||previousTag!==view.tags.size||previousSize!==view.resolution))notice('原筛选项已不存在，已更新筛选范围。');
 if(interrupted){interrupted.checked=true;paintRecovery()}
 if(by('disks')?.open)paintDrives();
 if(selected&&by('detail').open){
   const r=items.get(selected);
   if(r){
      const title=textLinks(r.name),info=facts(r);
      if(by('mediaTitle').textContent!==r.name)by('mediaTitle').innerHTML=title;
      if(by('facts').innerHTML!==info)by('facts').innerHTML=info;
      placeRows(r);toggleStarLabel(r);if(db.studio)StudioUI.details(r)
   }else if(db.studio)by('detail').close()
 }
 restoreFocus(focus)
}
async function read(force=false){
 if(polling){queued=queued||force;return}
 polling=true;
 try{
    const data=await rpc(!db?'snapshot':force?'refresh':'poll',{revision:db?.revision??-1,session:db?.session||''});
    if(data.items){
      const previous=drives;
      apply(data);
      if(previous.size&&!force&&!interrupted){
        const diff=data.drives.filter(d=>previous.get(d.id)?.status!==d.status);
        if(diff.length)notice(diff.map(d=>d.label+' · '+nameMap[d.status]).join('，'))
      }
    }
 }catch{
    if(!db){by('title').textContent='读取失败';by('empty').hidden=false;by('empty').textContent='请检查本机片库是否可用，然后点击刷新。'}
    else if(force)err()
 }finally{polling=false;if(queued){queued=false;read(true)}}
}
async function favorite(id){
 if(client)return client.star(id);
 if(db.studio)return StudioUI.star(id);
 const r=items.get(id);if(!r||r.candidate||r.saving)return;
 const selectedFlag=!r.favorite;
 r.saving=true;
 try{
    await rpc('favorite',{id,selected:selectedFlag});
    const actual=items.get(id);if(!actual)return;
    actual.favorite=selectedFlag;
    const favoriteSet=group('stars').ids;
    if(selectedFlag)favoriteSet.add(id);else favoriteSet.delete(id);
    drawTree();
    const button=by('results').querySelector('[data-star="'+CSS.escape(id)+'"]');
    if(button){button.setAttribute('aria-pressed',String(selectedFlag));button.ariaLabel=selectedFlag?'取消收藏':'收藏'}
    if(selected===id)toggleStarLabel(actual);
    if(view.scope==='stars')render(false,selectedAnchor())
 }catch{err()}finally{r.saving=false}
}
function updateLayout(){by('shell').classList.toggle('noside',by('expand').hidden);by('expand').hidden=!by('expand').hidden;document.querySelector('aside').hidden=!by('expand').hidden}
for(const b of document.querySelectorAll('[data-icon]'))b.innerHTML=icon(b.dataset.icon)+b.innerHTML;
by('tree').addEventListener('contextmenu',e=>{
 const b=e.target.closest('[data-volume]')
 if(b&&drives.get(b.dataset.volume)?.canAlias){e.preventDefault();StudioUI.alias(b.dataset.volume)}
});
by('tree').onclick=e=>{
 const target=e.target.closest('button');if(!target)return;
 if(target.dataset.driveAlias){StudioUI.alias(target.dataset.driveAlias);return}
 if(target.id==='checkDuplicates'){DuplicatePanel.open();return}
 const f=focusSnapshot(),{volume,go,group,fold}=target.dataset;
 if(volume)selectVolume(volume);
 if(go)activate(go);
 if(group||fold){const k=fold||group;if(view.open.has(k))view.open.delete(k);else view.open.add(k);drawTree()}
 restoreFocus(f)
};
by('results').onclick=e=>{
 const s=e.target.closest('[data-star]'),hit=e.target.closest('[data-detail]'),play=e.target.closest('[data-play]');
 if(s)favorite(s.dataset.star);else if(hit)showDetails(hit.dataset.detail);else if(play)playMedia(play.dataset.play,false,true)
};
// Keep native text selection and the separate detail dialog outside this menu.
const mediaMenu=by('mediaMenu');
let menuAnchor=null,dragTicket=null;
function closeMediaMenu(restore=false){
 if(mediaMenu.hidden)return;
 mediaMenu.hidden=true;
 if(restore)menuAnchor?.focus({preventScroll:true});
 menuAnchor=null
}
function openMediaMenu(node,x,y,keyboard=false){
 const row=items.get(node.dataset.item);
 if(!row)return;
 const p=livePlace(row);
 mediaMenu.dataset.id=row.id;
 for(const button of mediaMenu.children){
   const k=button.dataset.itemAction;
   button.hidden=k!=='details'&&(!p||k==='resume'&&!resumable(row,p));
   if(client)client.menu(button,k,row,p);
   if(db.studio)StudioUI.menu(button,k,row)
 }
 menuAnchor=node.querySelector('.hit');
 mediaMenu.hidden=false;
 mediaMenu.style.left=Math.max(6,Math.min(x,innerWidth-mediaMenu.offsetWidth-6))+'px';
 mediaMenu.style.top=Math.max(6,Math.min(y,innerHeight-mediaMenu.offsetHeight-6))+'px';
 if(keyboard)mediaMenu.querySelector('button:not([hidden])').focus({preventScroll:true})
}
by('results').oncontextmenu=e=>{
 const node=e.target.closest?.('[data-item]');if(!node)return;
 e.preventDefault();openMediaMenu(node,e.clientX,e.clientY)
};
mediaMenu.oncontextmenu=e=>e.preventDefault();
async function appendMedia(row){
 const entry=queueEntry(row);
 if(!entry)return;
 try{await rpc('appendQueue',{entries:[entry]});notice('已加入播放列表')}
 catch{err()}
}
mediaMenu.onclick=e=>{
 const target=e.target.closest('[data-item-action]');
 if(!target||target.hidden)return;
 const action=target.dataset.itemAction,row=items.get(mediaMenu.dataset.id);
 closeMediaMenu(true);
 if(!row)return;
 if(action==='details'){showDetails(row.id);return}
 if(client&&client.action(action,row))return;
 if(db.studio&&StudioUI.action(action,row))return;
 const entry=queueEntry(row);if(!entry)return;
 if(action==='reveal')rpc('revealMedia',entry).catch(err);
 else if(action==='append')appendMedia(row);
 else playMedia(row.id,action==='resume',true,action==='sequence')
};
document.addEventListener('pointerdown',e=>{if(!mediaMenu.contains(e.target))closeMediaMenu()});
document.addEventListener('keydown',e=>{
 const node=e.target.closest?.('[data-item]');
 if(node&&(e.key==='ContextMenu'||(e.shiftKey&&e.key==='F10'))){
   const r=node.getBoundingClientRect();
   e.preventDefault();openMediaMenu(node,r.left+30,r.top+20,true);return
 }
 if(mediaMenu.hidden)return;
 if(e.key==='Escape'||e.key==='Tab'){closeMediaMenu(true);if(e.key==='Escape')e.preventDefault();return}
 if(e.key==='ArrowUp'||e.key==='ArrowDown'){
   const buttons=[...mediaMenu.querySelectorAll('button:not([hidden])')];
   const index=buttons.indexOf(document.activeElement);
   buttons[index<0?0:(index+(e.key==='ArrowDown'?1:-1)+buttons.length)%buttons.length].focus({preventScroll:true});
   e.preventDefault()
 }
});
by('scroll').addEventListener('scroll',()=>closeMediaMenu(),{passive:true});
window.addEventListener('resize',()=>closeMediaMenu());
window.addEventListener('blur',()=>closeMediaMenu());
by('results').addEventListener('dragstart',e=>{
 const id=e.target.closest('[data-play]')?.dataset.play;
 if(!id||!e.dataTransfer||!livePlace(items.get(id)))return;
 if(client){client.drag(e,id);return}
 const ticket='mora-queue:'+crypto.randomUUID();
 dragTicket={ticket,id,expires:Date.now()+60000};
 e.dataTransfer.effectAllowed='copy';
 e.dataTransfer.setData('text/plain',ticket)
});
by('results').addEventListener('dragend',()=>{
 const current=dragTicket;setTimeout(()=>{if(current===dragTicket)dragTicket=null},1500)
});
if(!client)window.framePlayerDrop=(ticket,append)=>{
 if(!dragTicket||ticket!==dragTicket.ticket||dragTicket.expires<Date.now())return;
 const row=items.get(dragTicket.id);dragTicket=null;
 if(!livePlace(row))return;
 if(append)appendMedia(row);else playMedia(row.id,false,true,false,true)
};
by('prev').onclick=()=>{view.page--;render();by('scroll').scrollTop=0};
by('next').onclick=()=>{view.page++;render();by('scroll').scrollTop=0};
by('page').onchange=e=>{view.page=Number(e.target.value);render();by('scroll').scrollTop=0};
by('size').onchange=e=>{view.size=Number(e.target.value);render(true)};
by('search').oninput=()=>{if(db)render(true)};
function tagMenu(open){
 by('tagMenu').hidden=!open;
 by('tag').setAttribute('aria-expanded',String(open))
}
by('tag').onclick=()=>tagMenu(by('tagMenu').hidden);
by('tagChoices').onchange=({target:t})=>{
 if(t.checked)view.tags.add(t.value);else view.tags.delete(t.value);
 render(true)
};
by('clearTags').onclick=()=>{view.tags.clear();render(true);by('tag').focus()};
document.addEventListener('pointerdown',e=>{if(!e.target.closest('.tagPicker'))tagMenu(false)},true);
document.addEventListener('focusin',e=>{if(!e.target.closest('.tagPicker'))tagMenu(false)});
document.addEventListener('keydown',e=>{
 if(e.key==='Escape'&&!by('tagMenu').hidden){e.stopImmediatePropagation();e.preventDefault();tagMenu(false);by('tag').focus()}
},true);
const resButton=by('resolution'),resMenu=by('resolutionMenu');
function expandFormats(key,open){
 const button=by('toggle-'+key),group=by('formats-'+key);
 if(!button||!group)return;
 if(open)openFormats.add(key);else openFormats.delete(key);
 button.setAttribute('aria-expanded',String(open));
 group.hidden=!open
}
function setResolutionMenu(open,restore=false){
 resMenu.hidden=!open;
 resButton.setAttribute('aria-expanded',String(open));
 if(open){
   tagMenu(false);
   const selected=resMenu.querySelector('[aria-checked=true]')
   if(selected?.closest('.qualityChildren'))expandFormats(FrameQuality.parent(view.resolution),true)
   selected?.focus()
 }else if(restore)resButton.focus({preventScroll:true})
}
resButton.onclick=()=>setResolutionMenu(resMenu.hidden);
resButton.onkeydown=e=>{
 if(['ArrowDown','ArrowUp'].includes(e.key)){e.preventDefault();setResolutionMenu(true)}
};
resMenu.onclick=e=>{
 const toggle=e.target.closest('[data-quality]');
 if(toggle){
   expandFormats(toggle.dataset.quality,toggle.getAttribute('aria-expanded')!=='true')
   toggle.focus({preventScroll:true})
   return
 }
 const option=e.target.closest('[data-size]');
 if(!option)return;
 setResolutionMenu(false,true);
 if(view.resolution!==option.dataset.size){
   view.resolution=option.dataset.size;
   render(true)
 }
};
resMenu.onkeydown=e=>{
 if(e.key==='Tab'){setResolutionMenu(false,true);return}
 if(e.key==='Escape'){e.preventDefault();e.stopPropagation();setResolutionMenu(false,true);return}
 const key=e.target.dataset.quality??e.target.dataset.size;
 if(key===undefined)return;
 const tier=FrameQuality.parent(key),group=by('formats-'+tier);
 if(group&&(e.key==='ArrowRight'||e.key==='ArrowLeft')){
   e.preventDefault();
   const open=e.key==='ArrowRight'
   expandFormats(tier,open);
   (open?group.querySelector('[data-size]'):by('size-'+tier)).focus()
   return
 }
 const options=[...resMenu.querySelectorAll('[data-size]')].filter(el=>!el.closest('[hidden]'));
 const i=options.indexOf(by('size-'+(key||'any')));
 const next={ArrowDown:(i+1)%options.length,ArrowUp:(i+options.length-1)%options.length,Home:0,End:options.length-1}[e.key];
 if(Number.isInteger(next)){e.preventDefault();options[next].focus()}
};
for(const event of ['pointerdown','focusin'])document.addEventListener(event,e=>{
 if(!resMenu.hidden&&!e.target.closest('.resolutionPicker'))setResolutionMenu(false)
},true);
window.addEventListener('blur',()=>setResolutionMenu(false));
by('layout').onclick=e=>{
 const b=e.target.closest('button');if(b&&db){view.layout=b.dataset.mode;render()}
};
by('presence').onclick=e=>{
 const b=e.target.closest('button');if(b&&db){view.presence=b.dataset.presence;render(true)}
};
by('privacy').onclick=()=>{
 if(client)return client.privacy();
 const on=document.body.classList.toggle('protected');
 by('privacy').setAttribute('aria-pressed',String(on));
 by('privacy').innerHTML=icon(on?'eye':'show')
};
by('collapse').onclick=by('expand').onclick=updateLayout;
by('refresh').onclick=()=>client?client.refresh():read(true);
if(client){
 client.ready({apply,selectVolume,activate,closeMediaMenu,cache,view,by,icon,notice,selectedAnchor,render,getRows:()=>matches});
}else{
by('diskButton').onclick=()=>{if(db?.studio)return StudioUI.sources();if(db){paintDrives();by('disks').showModal()}};
by('driveList').onclick=e=>{
 const b=e.target.closest('[data-visit]');if(!b)return;
 by('disks').close();selectVolume(b.dataset.visit)
};
by('plug').onclick=async()=>{
 const b=by('plug');b.disabled=true;
 try{apply(await rpc('selectCopy',{connected:!db.copyAttached}))}
 catch{err()}finally{b.disabled=false}
};
by('detailStar').onclick=()=>favorite(selected);
by('edit').onclick=showEdit;
by('editForm').onsubmit=async e=>{
 e.preventDefault();
 const id=selected;by('save').disabled=true;
 try{
    await rpc('edit',{id,...(db.studio?{series:by('editSeries').value,season:Number(by('editSeason').value)||null,episode:Number(by('editEpisode').value)||null}:{}),title:by('editName').value,work:by('editWork').value,tags:by('editTags').value,web:by('editLink').value,credit:by('editCredit').value});
    by('editor').close();
    const data=await rpc('snapshot');apply(data);
    if(selected===id&&by('detail').open)showDetails(id);
    notice(db.studio?.personal?'已保存到 V2 副本':db.studio?'已写入片源档案':'已保存到开发库')
 }catch(e){
   if(String(e).includes('invalid-source'))by('editIssue').textContent='请填写有效的 X 原帖、YouTube 视频或不含查询参数的永久网页链接。';
   else err()
 }finally{by('save').disabled=false}
};
by('detail').onmousedown=e=>{
 if(e.button===0&&!e.ctrlKey&&!e.shiftKey&&e.target.matches('[data-page-url]'))getSelection().removeAllRanges()
};
by('detail').onclick=e=>{
 const link=e.target.closest('[data-page-url]');if(!link)return;
 const s=getSelection();if(e.detail&&!s.isCollapsed&&s.containsNode(link,true))return;
 rpc('openLink',{url:link.dataset.pageUrl}).catch(err)
};
by('detail').onkeydown=e=>{
 if(e.key==='Enter'&&e.target.matches('[data-page-url]')){e.preventDefault();if(!e.repeat)e.target.click()}
};
document.querySelectorAll('[data-close]').forEach(b=>b.onclick=()=>by(b.dataset.close).close());
by('detail').onclose=()=>{if(playingId===selected&&['opening','checking','loading'].includes(playerState))rpc('stopSGate').catch(err);selected=null;by('largeImage').removeAttribute('src')};
document.addEventListener('visibilitychange',()=>{if(!document.hidden)read()});
window.frameVolumesChanged=()=>read(true);
read();setInterval(()=>{if(!document.hidden)read()},4500);
}
