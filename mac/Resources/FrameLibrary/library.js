'use strict';
const el=id=>document.getElementById(id);
const english=new URLSearchParams(location.search).get('lang')==='en';
const t=(zh,en)=>english?en:zh;
document.documentElement.lang=t('zh-CN','en');
document.title=t('Frame · 片库','Frame · Library');
if(english){
 document.querySelectorAll('[data-en]').forEach(node=>{node.textContent=node.dataset.en});
 document.querySelectorAll('[data-en-placeholder]').forEach(node=>{node.placeholder=node.dataset.enPlaceholder});
 document.querySelectorAll('[data-en-label]').forEach(node=>{node.setAttribute('aria-label',node.dataset.enLabel)});
}
const esc=value=>String(value??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const rpc=(method,params={})=>window.webkit.messageHandlers.frameArchive.postMessage({method,params});
const standaloneSources=new URLSearchParams(location.search).get('view')==='sources';
const tabs={media:t('媒体库','Media Library'),cloud:t('云盘','Cloud')};
const sourceTitle=t('片源管理','Sources');
let frameClient=null;
let frameView='media';
const favoritesEntryID='smart:favorites';
const xOverviewID='path/x.com';
if(standaloneSources)document.title=t('Frame · 片源管理','Frame · Sources');
const statusText={online:t('可播放','Available'),offline:t('磁盘离线','Disk offline'),missing:t('文件缺失','File missing'),permission_denied:t('没有读取权限','Permission denied'),conflict:t('需要核对','Needs review')};
let db={volumes:[],series:[],assets:[],candidates:[]},tab=standaloneSources?'sources':'media',seriesID=null,busy=false,loading=false,loaded=false;
let selection=new Set(),editing=null;
let snapshotRequest=0;
let lastSnapshot='',classicKey='',pollFailure=false,mediaTag='',mediaVolume='';
let mediaCatalog={groups:[],tags:[]};
// The native host injects the saved preference before any library content is drawn.
history.scrollRestoration='manual';
let pendingPosition=standaloneSources?null:window.moraLibraryPosition;
let mediaLayout=pendingPosition?.mediaLayout==='list'?'list':'card';
let mediaSidebarCollapsed=pendingPosition?.mediaSidebarCollapsed===true;
const availabilityOptions=[['all',t('全部','All')],['offline',t('离线','Offline')],['online',t('在线','Online')]];
let mediaAvailability=window.moraEmbedded?'all':pendingPosition?.mediaAvailability||(pendingPosition?.mediaOnline===false?'offline':'online');
let favoriteAvailability=pendingPosition?.seriesID===favoritesEntryID?pendingPosition.mediaAvailability||'all':'all';
function displayedAvailability(){return seriesID===favoritesEntryID?favoriteAvailability:mediaAvailability}
const mediaPageSizes=[20,50,100];
let mediaPageSize=mediaPageSizes.includes(pendingPosition?.mediaPageSize)?pendingPosition.mediaPageSize:mediaPageSizes[0];
let mediaPage=Number.isSafeInteger(pendingPosition?.mediaPage)&&pendingPosition.mediaPage>0?pendingPosition.mediaPage:1;
mediaTag=pendingPosition?.mediaTag||'';
const expandedMediaBranches=new Set();
let blurSensitivePreviews=window.moraBlursSensitivePreviews!==false;
const previewBlurToggle=el('previewBlur');
if(!standaloneSources&&pendingPosition && Object.hasOwn(tabs,pendingPosition.tab)){
 tab=pendingPosition.tab;
 seriesID=tab==='media'?pendingPosition.seriesID:null;
 mediaVolume=tab==='media'?(pendingPosition.volumeID||''):'';
 el('search').value=pendingPosition.query||'';
}else pendingPosition=null;
let savedPosition='';
function browsingPosition(){
 return {tab,seriesID,volumeID:mediaVolume||null,mediaLayout,cloudLayout:cloud.layout,mediaSidebarCollapsed,mediaAvailability:displayedAvailability(),mediaTag,mediaPage,mediaPageSize,
   query:el('search').value,scrollY:Math.max(0,window.scrollY)};
}
function rememberPosition(){
 if(standaloneSources||pendingPosition||!Object.hasOwn(window,'moraLibraryPosition'))return;
 const position=browsingPosition(),key=JSON.stringify(position);
 if(key===savedPosition)return;
 savedPosition=key;
 rpc('saveLibraryPosition',position).catch(()=>{if(savedPosition===key)savedPosition=''});
}
function applyPosition(position){
 if(position)window.scrollTo(0,position.scrollY||0);
 pendingPosition=null;rememberPosition();
}
function navigateLibrary(nextTab,nextSeries=null,volumeID=''){
 if(standaloneSources)return;
 closeMediaContextMenu();
 tab=nextTab;seriesID=nextSeries;mediaVolume=volumeID;mediaPage=1;pendingPosition=null;selection.clear();el('search').value='';
 if(tab==='media')expandMediaPath(findLibraryEntry(seriesID));
 notice();
 draw();window.scrollTo(0,0);
 if(tab==='media')revealSelectedMediaNode();
 rememberPosition();
 if(tab==='cloud'){if(!cloud.status)cloudAction('refresh')}
 else if(!loaded)poll();
 else if(tab==='sources'){readScan();if(!aiConfigLoaded)readAiConfig();if(!el('aiReview').open&&!aiDraftDirty&&!aiDraftSavePromise)readAiDraft(true)}
}
function mediaTitle(a){
 const titles=a.localized_titles;
 const localized=titles?.[t('zh','en')]||titles?.original;
 if(typeof localized==='string'&&localized.trim())return localized;
 const meta=a.metadata||{}, archive=meta.legacy_frame?.translation_zh;
 const values=Array.isArray(a.sources)&&a.sources.length?a.sources:meta.sources;
 const src=Array.isArray(values)?values.filter(row=>row&&typeof row==='object'):[];
 const choices=[a.display_title,a.title,meta.title,typeof archive==='string'?archive:archive?.title];
 for(const row of src){choices.push(row.post_title,row.title)}
 const good=choices.find(v=>typeof v==='string'&&v.trim()&&!/^(?:\d{8,}(?:\.[a-z0-9]+)?|video|untitled)$/i.test(v.trim()));
 if(good)return good.trim();
 const post=src.find(r=>typeof r.post_text==='string'&&r.post_text.trim());
 return post?.post_text.replace(/https?:\/\/\S+/g,'').trim().slice(0,180)||a.title||a.relative_path?.split('/').pop()||a.asset_uuid;
}
function assetDetails(a){
 const meta=a.metadata||{},file={...meta.file,...a.file},tech=meta.technical||{},seconds=tech.duration_seconds;
 const channel=meta.channel==='x'||a.browse_path?.[0]?.id==='x.com'?'X':meta.channel;
 const sources=[...new Set([volume(a),channel].filter(Boolean))];
 const technical=[];
 if(Number.isFinite(file.bytes))technical.push(bytes(file.bytes));
 if(Number.isFinite(seconds)&&seconds>0){const n=Math.round(seconds);technical.push(n>=3600?`${Math.floor(n/3600)}:${String(Math.floor(n/60)%60).padStart(2,'0')}:${String(n%60).padStart(2,'0')}`:`${Math.floor(n/60)}:${String(n%60).padStart(2,'0')}`)}
 return {sources,technical};
}


function volume(a){return db.volumes.find(v=>v.volume_id===a.volume_id)?.label||a.volume_id}
function volumeKey(vol){return vol.legacy_volume_id||vol.volume_id}
function mediaDisk(){return db.volumes.find(v=>volumeKey(v)===mediaVolume)}
function onMediaDisk(a){return !mediaVolume||a.volume_id===mediaDisk()?.volume_id}
function librarySerials(asset){
 const meta=asset.metadata||{}
 const values=[...(asset.serials||[]),asset.serial,meta.serial,meta.legacy_frame?.serial]
 return [...new Set(values.filter(s=>typeof s==='string'&&/^X-[0-9]{6,}$/i.test(s.trim())).map(s=>s.trim().toUpperCase()))]
}
function matched(...parts){const query=el('search').value.trim().toLowerCase();return !query||parts.some(p=>String(p||'').toLowerCase().includes(query))}
function cleanTags(value){
 if(Array.isArray(value))return [...new Set(value.map(item=>String(item||'').trim()).filter(Boolean))];
 if(typeof value==='string')return [...new Set(value.split(/[,，|]/).map(item=>item.trim()).filter(Boolean))];
 return [];
}
function assetTags(asset){return cleanTags(asset.tags||asset.metadata?.tags||asset.series?.tags)}
function explicitWorkTitle(asset,series){
 return String(asset.work_title||asset.metadata?.work_title||asset.series?.work_title||series?.work_title||'').trim()||null;
}
function editions(){
 const by=new Map(db.series.map(s=>[s.series_uuid,{...s,kind:s.kind||s.group_kind||'series',items:[],tags:cleanTags(s.tags)}]));
 for(const a of db.assets){
  if(!a.series_uuid)continue;
  if(!by.has(a.series_uuid))by.set(a.series_uuid,{series_uuid:a.series_uuid,title:a.series_title||a.series_uuid,kind:a.group_kind||'series',expected_episode_count:a.expected_episode_count,items:[],tags:[]});
  const group=by.get(a.series_uuid);group.items.push(a);group.work_title=group.work_title||explicitWorkTitle(a,group);group.tags=[...new Set([...group.tags,...assetTags(a)])];
 }
 return Array.from(by.values()).sort((a,b)=>String(a.title).localeCompare(String(b.title),'zh-CN',{numeric:true}));
}
const bbcCollectionID = 'smart:bbc-documentaries';
function addMediaPath(roots, folders, asset) {
  const path=asset.browse_path;
  if(!Array.isArray(path)||!path.length||!path.every(part=>typeof part?.id==='string'&&part.id))return false;
  let parent=null,key='path';
  for(const part of path){
    key+='/'+encodeURIComponent(part.id);
    let folder=folders.get(key);
    if(!folder){
      folder={entry_id:key,title:t(part.title_zh||part.title,part.title_en||part.title)||part.id,
        kind:'folder',parentID:parent?.entry_id||null,children:[],items:[]};
      folders.set(key,folder);
      (parent?.children||roots).push(folder);
    }
    folder.items.push(asset);
    parent=folder;
  }
  return true;
}
function buildMediaCatalog() {
  const seriesByID = new Map(db.series.map(series => [series.series_uuid, series]));
  const regular = new Map(), documentaries = new Map(), folders = new Map(), roots = [], allTags = new Set();
  for (const asset of db.assets) {
    const tags = assetTags(asset);
    tags.forEach(tag=>allTags.add(tag));
    if(addMediaPath(roots,folders,asset))continue;
    const isBBC = asset.legacyBBC ?? (tags.some(v => v.toUpperCase() === 'BBC') && tags.includes('纪录片'));
    const work = explicitWorkTitle(asset, null);
    if (!asset.series_uuid && !work && !isBBC) continue;
    const id = work ? 'work:' + work : asset.series_uuid || 'asset:' + asset.asset_uuid;
    const series = seriesByID.get(asset.series_uuid);
    const sourceTitle = asset.series_title || series?.title || mediaTitle(asset);
    const sourceKind = asset.series_uuid ? asset.group_kind || series?.kind || 'series' : 'standalone';
    const byWork = isBBC ? documentaries : regular;
    if (!byWork.has(id)) {
      const key = isBBC ? 'bbc:' + id : id;
      byWork.set(id, {entry_id:key, series_uuid:key, title:work || sourceTitle, kind:work ? 'work' : sourceKind,
        expected_episode_count: work ? null : series?.expected_episode_count, items:[], children:[], parentID:isBBC ? bbcCollectionID : null});
    }
    const entry = byWork.get(id);
    if (work) {
      const sourceID=asset.series_uuid||'asset:'+asset.asset_uuid;
      let child=entry.children.find(value=>value.series_uuid===sourceID);
      if(!child){
        const title=sourceKind==='series'&&sourceTitle===entry.title?t('电视剧正片','Main series'):sourceTitle;
        child={entry_id:`edition:${encodeURIComponent(entry.entry_id)}/${encodeURIComponent(sourceID)}`,series_uuid:sourceID,
          parentID:entry.entry_id,title,kind:sourceKind,expected_episode_count:series?.expected_episode_count,items:[],children:[]};
        entry.children.push(child);
      }
      child.items.push(asset);
    }
    entry.items.push(asset);
  }
  const byTitle = (a,b) => a.title.localeCompare(b.title,t('zh-CN','en'),{numeric:true});
  const entries = [...regular.values()].sort(byTitle);
  if (documentaries.size) {
    const children = [...documentaries.values()].sort(byTitle);
    entries.unshift({entry_id:bbcCollectionID, title:t('BBC 纪录片','BBC documentaries'), kind:'smart',
      children, items:children.flatMap(child => child.items)});
  }
  for(const folder of folders.values())folder.children.sort(byTitle);
  for(const group of [...regular.values(),...documentaries.values()]){
    group.children.sort((a,b)=>(a.kind==='collection')-(b.kind==='collection')||byTitle(a,b));
  }
  const favorites={entry_id:favoritesEntryID,title:t('我的收藏','My Favorites'),kind:'smart',children:[],
    items:db.assets.filter(asset=>asset.is_favorite===true)};
  return {groups:[favorites,...roots.sort(byTitle),...entries],tags:[...allTags].sort((a,b)=>a.localeCompare(b,t('zh-CN','en')))};
}
function libraryChildren(entry) {
  return entry.kind==='smart'||entry.kind==='folder'||(entry.kind==='work'&&entry.children.length>1)?entry.children:[];
}
function findLibraryEntry(id) {
  if (!id) return null;
  const pending=[...mediaCatalog.groups];
  while(pending.length){
    const entry=pending.pop();
    if (entry.entry_id === id) return entry;
    pending.push(...libraryChildren(entry));
  }
  return null;
}
function mediaPath(entry){
 const path=[];
 for(let node=entry;node;node=findLibraryEntry(node.parentID))path.unshift(node);
 return path;
}
function expandMediaPath(entry){
 for(const node of mediaPath(entry)){
   if(libraryChildren(node).length)expandedMediaBranches.add(node.entry_id);
 }
}
function mediaEntryTitle(entry){return entry.title||entry.entry_id}
let mediaBreadcrumbMarkup='',mediaTreeMarkup='';
function drawMediaNavigation(entry){
 el('mediaNavigation').hidden=tab!=='media';
 updateMediaSidebar();
 if(tab!=='media')return;
 const trail=[{entry_id:'',title:tabs.media},...mediaPath(entry)];
 const markup=trail.map((node,index)=>{
   const title=esc(mediaEntryTitle(node)),id=esc(node.entry_id);
   const separator=index?'<span class="media-crumb-separator" aria-hidden="true">›</span>':'';
   const label=index===trail.length-1
     ? `<span aria-current="page" tabindex="-1" title="${title}">${title}</span>`
     : `<button type="button" data-action="media-crumb" data-id="${id}" title="${title}">${title}</button>`;
   return `<li>${separator}${label}</li>`;
 }).join('');
 if(markup!==mediaBreadcrumbMarkup){
   const breadcrumbs=el('mediaBreadcrumbs');
   breadcrumbs.firstElementChild.innerHTML=markup;
   breadcrumbs.scrollLeft=breadcrumbs.scrollWidth;
   mediaBreadcrumbMarkup=markup;
 }
}
function updateMediaSidebar(){
 const visible=tab==='media'&&!mediaSidebarCollapsed;
 const toggle=el('mediaSidebarToggle');
 const label=visible?t('收起目录','Hide folders'):t('展开目录','Show folders');
 el('mediaSidebar').hidden=!visible;
 el('libraryLayout').classList.toggle('with-media-sidebar',visible);
 toggle.setAttribute('aria-expanded',String(visible));
 toggle.setAttribute('aria-label',label);
 toggle.title=label;
 if(visible)drawMediaTree();
}
function mediaTreeEntries(entries){return mediaVolume?entries.filter(entry=>entry.entry_id===favoritesEntryID||entry.items.some(onMediaDisk)):entries}
function mediaTreeNodes(entries){
 return entries.map(entry=>{
   const id=esc(entry.entry_id),title=esc(mediaEntryTitle(entry));
   const children=mediaTreeEntries(libraryChildren(entry)),open=expandedMediaBranches.has(entry.entry_id);
   const current=entry.entry_id===seriesID?'aria-current="page"':'';
   if(entry.entry_id===favoritesEntryID){
     return `<li><button type="button" class="media-tree-link media-tree-root" data-action="media-tree-go" data-id="${id}" ${current}>
       ${title} <span class="media-favorite-count">${entry.items.length}</span></button></li>`;
   }
   const branchID='media-branch-'+encodeURIComponent(entry.entry_id);
   const disclosureLabel=open?t('收起目录','Collapse folder'):t('展开目录','Expand folder');
   const disclosure=children.length
     ? `<button type="button" class="media-tree-disclosure" data-action="media-tree-branch" data-id="${id}"
          aria-controls="${branchID}" aria-expanded="${open}" aria-label="${disclosureLabel} · ${title}"></button>`
     : '<span class="media-tree-indent" aria-hidden="true"></span>';
   const branch=children.length?`<ul id="${branchID}" ${open?'':'hidden'}>${open?mediaTreeNodes(children):''}</ul>`:'';
   return `<li><div class="media-tree-row">${disclosure}<button type="button" class="media-tree-link" data-action="media-tree-go"
     data-id="${id}" ${current} title="${title}">${title}</button></div>${branch}</li>`;
 }).join('');
}

const folderNameOrder=new Intl.Collator(t('zh-CN','en'),{numeric:true,sensitivity:'base'});
function directoryPlaybackOrder(a,b){
 if(numbered(a)&&numbered(b)){
   const episodeOrder=(seasonNumber(a)??-1)-(seasonNumber(b)??-1)||a.episode_number-b.episode_number;
   if(episodeOrder)return episodeOrder;
 }else if(numbered(a)!==numbered(b))return numbered(a)?-1:1;
 if(collectionNumbered(a)&&collectionNumbered(b)){
   const sequenceOrder=a.sequence_number-b.sequence_number;
   if(sequenceOrder)return sequenceOrder;
 }else if(collectionNumbered(a)!==collectionNumbered(b))return collectionNumbered(a)?-1:1;
 return folderNameOrder.compare(a.relative_path||mediaTitle(a),b.relative_path||mediaTitle(b));
}
const folderMenu=el('mediaContextMenu'),itemMenu=el('mediaItemMenu');
let activeMenu=null,folderMenuState=null;
function closeMediaContextMenu(){
 if(!activeMenu)return;
 activeMenu.hidden=true;
 activeMenu=null;
 folderMenuState?.dismiss?.();
 folderMenuState=null;
 delete itemMenu.dataset.assetId;
}
function openMediaMenu(menu,x,y){
 activeMenu=menu;
 menu.hidden=false;
 const bounds=menu.getBoundingClientRect(),padding=8;
 menu.style.left=Math.max(padding,Math.min(x,window.innerWidth-bounds.width-padding))+'px';
 menu.style.top=Math.max(padding,Math.min(y,window.innerHeight-bounds.height-padding))+'px';
 (menu.querySelector('button:enabled')||menu).focus({preventScroll:true});
}
function showItemMenu(id,actions,event){
 itemMenu.dataset.assetId=id;
 for(const button of itemMenu.querySelectorAll('button')){
   const enabled=actions[button.dataset.itemAction];
   button.hidden=enabled===undefined;
   button.disabled=!enabled;
 }
 openMediaMenu(itemMenu,event.clientX,event.clientY);
}
function setFolderMenuCounts(counts){
 folderMenu.setAttribute('aria-busy',String(!counts));
 for(const button of folderMenu.querySelectorAll('button')){
   const count=counts?.[button.dataset.contextAction];
   button.disabled=!count;
   button.querySelector('.queue-count').textContent=count??'…';
 }
}
function showMediaContextMenu(target,x,y){
 closeMediaContextMenu();
 const entryID=target.dataset.id,entry=findLibraryEntry(entryID);
 if(entryID&&!entry)return;
 // Folder membership includes descendants and is independent of the visible page or search.
 const queues={play:[],slideshow:[]},seen=new Set();
 for(const asset of entry?.items||db.assets){
   if(!asset.asset_uuid||seen.has(asset.asset_uuid)||asset.status!=='online'||asset.legacy_pending||(entryID!==favoritesEntryID&&!onMediaDisk(asset)))continue;
   const kind=mediaPlaybackKind(asset);
   if(!kind)continue;
   seen.add(asset.asset_uuid);
   queues[kind==='image'?'slideshow':'play'].push(asset);
 }
 folderMenuState={select(action){
   const assets=queues[action].sort(directoryPlaybackOrder);
   operation(()=>rpc(action==='slideshow'?'openSlideshow':'openSequence',{
     ids:assets.map(asset=>asset.asset_uuid),titles:assets.map(mediaTitle)
   }).then(()=>''));
 }};
 setFolderMenuCounts({play:queues.play.length,slideshow:queues.slideshow.length});
 openMediaMenu(folderMenu,x,y);
}
function drawMediaTree(){
 const root=esc(mediaDisk()?.label||t('全部媒体','All media'));
 const markup=`<ul><li><button type="button" class="media-tree-link media-tree-root" data-action="media-tree-go"
   data-id="" ${seriesID?'':'aria-current="page"'}>${root}</button></li>${mediaTreeNodes(mediaTreeEntries(mediaCatalog.groups))}</ul>`;
 if(markup===mediaTreeMarkup)return;
 const sidebar=el('mediaSidebar'),scroll=sidebar.scrollTop;
 el('mediaTree').innerHTML=markup;
 sidebar.scrollTop=scroll;
 mediaTreeMarkup=markup;
}
function revealSelectedMediaNode(){
 const sidebar=el('mediaSidebar'),selected=el('mediaTree').querySelector('[aria-current="page"]');
 if(sidebar.hidden||!selected)return;
 const viewport=sidebar.getBoundingClientRect(),row=selected.getBoundingClientRect();
 if(row.top<viewport.top)sidebar.scrollTop+=row.top-viewport.top;
 else if(row.bottom>viewport.bottom)sidebar.scrollTop+=row.bottom-viewport.bottom;
}
function focusMediaTree(action,id){
 el('mediaTree').querySelector(`[data-action="${action}"][data-id="${CSS.escape(id)}"]`)?.focus({preventScroll:true});
}
function numbered(a){return Number.isInteger(a.episode_number)&&a.episode_number>0}
function collectionNumbered(a){return a.group_kind==='collection'&&Number.isInteger(a.sequence_number)&&a.sequence_number>=0}
function seasonNumber(a){return Number.isInteger(a.season_number)&&a.season_number>=0?a.season_number:null}
function episodeKey(a){return `${seasonNumber(a)??'x'}:${a.episode_number}`}
function count(s) {
  const files = ['work', 'smart', 'standalone', 'folder'].includes(s.kind);
  const entries = new Set(), online = new Set();
  const items = s.items.filter(onMediaDisk);
  for (const a of items) {
    let key = 'file:' + a.asset_uuid;
    if (!files && numbered(a)) key = 'episode:' + episodeKey(a);
    else if (!files && collectionNumbered(a)) key = 'item:' + a.sequence_number;
    entries.add(key);
    if (a.status === 'online') online.add(key);
  }
  if(s.entry_id===favoritesEntryID)return t(`已收藏 ${entries.size} 个文件 · ${online.size} 个在线`,`${entries.size} favorites · ${online.size} online`);
  const unit = files ? '个文件' : s.kind === 'collection' ? '项' : '集';
  const total = !files && s.expected_episode_count ? '/' + s.expected_episode_count : '';
  return t(`已收录 ${entries.size}${total} ${unit} · ${online.size} ${unit}在线`,
    `${entries.size}${total} ${files ? 'files' : s.kind === 'collection' ? 'items' : 'episodes'} · ${online.size} online`);
}
function button(action,label,id='',kind='',disabled=false,accessibleLabel='',draggable=false){
 return `<button type="button" data-action="${action}" data-id="${esc(id)}" class="${kind}" ${disabled?'disabled':''}
   ${accessibleLabel?`aria-label="${esc(accessibleLabel)}"`:''} ${draggable?playbackDragAttributes(id):''}>${esc(label)}</button>`;
}
function notice(text=''){el('notice').textContent=text;el('notice').hidden=!text}
function setMoraCoverBlur(value,enabled){
 if(!Number.isInteger(value)||value<1||value>28||typeof enabled!=='boolean')return;
 document.documentElement.style.setProperty('--cover-blur-radius',value+'px');
 blurSensitivePreviews=enabled;
 updatePreviewBlur();
}
function updatePreviewBlur(){
 frameClient?.blur(blurSensitivePreviews);
 document.documentElement.classList.toggle('nsfw-protected',blurSensitivePreviews);
 previewBlurToggle.setAttribute('aria-checked',String(blurSensitivePreviews));
 previewBlurToggle.title=blurSensitivePreviews?t('封面模糊已开启','Preview blur on'):t('封面模糊已关闭','Preview blur off');
}
function placeLibraryTools(){
 const search=el('search'),sectionTools=el('sectionTools');
 const inMedia=tab==='media'&&!standaloneSources;
 sectionTools.hidden=!(tab==='sources'&&standaloneSources);
 const target=inMedia?el('mediaTools'):sectionTools;
 if(search.parentElement!==target)target.append(search,el('refresh'));
 const prompt=tab==='sources'?t('搜索扫描结果','Search discovered files'):t('搜索片库或编号','Search library or ID');
 search.hidden=tab==='cloud';
 search.placeholder=prompt;
 search.setAttribute('aria-label',prompt);
}
function draw(){
 document.querySelector('header').hidden=standaloneSources;
 if(frameClient){
   try{
     frameClient.show(frameView,tab,loaded?db:null);
     if(frameView==='v2'&&tab==='media')return;
   }catch{
     frameClient=null;frameView='media';
     document.body.classList.remove('liveFrame');
     el('frameView').hidden=true;
     notice(t('Frame V2 未能载入，已切换到经典片库。','Frame V2 is unavailable. Showing the classic library.'));
   }
 }
 if(!frameClient)el('tabs').innerHTML=standaloneSources?'':Object.entries(tabs).map(([id,label])=>`<button data-tab="${id}" aria-current="${tab===id}">${label}</button>`).join('')
   +button('open-settings',t('设置…','Settings…'),'library');
 const s=standaloneSources?null:findLibraryEntry(seriesID);
 placeLibraryTools();
 drawMediaNavigation(s);
 el('view').innerHTML=standaloneSources?sourceView():tab==='cloud'?cloudView():pendingPosition&&!loaded?empty(t('正在读取片库…','Loading library…')):mediaView(s);
 (el('cloudTools')||el('mediaTools')).prepend(previewBlurToggle);
 observeMediaPosters(el('view'));
 if(tab==='sources')paintScan();
}
function mediaLayoutSwitch(layout=mediaLayout,action='media-layout',disabled=false){
 return `<button type="button" class="media-switch media-layout-switch" data-action="${action}" role="switch"
   aria-label="${t('卡片视图','Card view')}" aria-checked="${layout==='card'}" title="${mediaLayoutHint(layout)}" ${disabled?'disabled':''}>
   <span class="media-switch-thumb" aria-hidden="true"></span>
   <span class="media-switch-choice media-switch-left media-layout-list" aria-hidden="true"></span>
   <span class="media-switch-choice media-switch-right media-layout-cards" aria-hidden="true"></span>
 </button>`;
}
function mediaLayoutHint(layout){
 return layout==='card'?t('切换到列表视图','Switch to list view'):t('切换到卡片视图','Switch to card view');
}
function updateLayoutSwitch(control,layout){
 control.setAttribute('aria-checked',String(layout==='card'));
 control.title=mediaLayoutHint(layout);
}
function mediaFilterSwitch(action,label,options,current){
 return `<div class="media-switch media-filter-switch" role="group" aria-label="${label}" data-selected="${current}" title="${label}">
   <span class="media-switch-thumb" aria-hidden="true"></span>
   ${options.map(([id,title])=>`<button type="button" data-action="${action}" data-id="${id}" aria-pressed="${id===current}">${title}</button>`).join('')}
 </div>`;
}
function mediaDisplayOptions(){
 const tags=mediaCatalog.tags;
 const tagOptions=tags.map(tag=>`<option value="${esc(tag)}" ${tag===mediaTag?'selected':''}>${esc(tag)}</option>`).join('');
 return `<div class="actions media-display" role="group" aria-label="${t('显示选项','Display options')}">
   <label class="media-option">${t('标签','Tag')} <select id="mediaTagFilter" ${tags.length?'':'disabled'}>
     <option value="">${t('全部','All')}</option>${tagOptions}</select></label>
   ${mediaFilterSwitch('media-availability',t('可用状态','Availability'),availabilityOptions,displayedAvailability())}
   ${mediaLayoutSwitch()}
 </div>`;
}
function mediaPageSizePicker(){
 const options=mediaPageSizes.map(size=>`<option value="${size}" ${size===mediaPageSize?'selected':''}>${size}</option>`).join('');
 return `<label class="media-option">${t('每页','Per page')} <select id="mediaPageSize">${options}</select></label>`;
}
function mediaPageItems(files){
 const start=(mediaPage-1)*mediaPageSize;
 return files.slice(start,start+mediaPageSize);
}
function mediaResultMarkup(items,entry){
 return items.map(asset=>mediaFile(asset,mediaFileNumber(asset),mediaFileContext(asset,entry))).join('');
}
function mediaPager(pages){
 if(pages<=1)return '';
 const options=Array.from({length:pages},(_,i)=>`<option value="${i+1}" ${i+1===mediaPage?'selected':''}>${i+1}</option>`).join('');
 return `<nav class="media-pagination" aria-label="${t('媒体分页','Media pages')}">
   ${button('media-page',t('上一页','Previous'),mediaPage-1,'',mediaPage===1)}
   <select data-media-page aria-label="${t('跳到页码','Jump to page')}">${options}</select>
   <span>/ ${pages}</span>
   ${button('media-page',t('下一页','Next'),mediaPage+1,'',mediaPage===pages)}
 </nav>`;
}
function mediaView(entry) {
 const disk=mediaDisk();
 const scope=disk?`<div class="media-disk-scope"><b>${esc(disk.label)}</b>${button('all-disks',t('全部磁盘','All disks'))}</div>`:'';
 const heading=`<div class="head media-head"><div><h1>${esc(entry?.title||tabs.media)}</h1>
   ${entry?.items.length?`<p>${esc(count(entry))}</p>`:''}</div>${mediaDisplayOptions()}</div>`+scope;
 return heading+`<div id="mediaListing">${mediaListing(entry)}</div>`;
}
function mediaListing(entry){
 const files=mediaRows(entry);
 const pages=Math.max(1,Math.ceil(files.length/mediaPageSize));
 mediaPage=Math.min(mediaPage,pages);
 const items=mediaPageItems(files);
 const canSelect=items.some(asset=>!asset.legacy_pending);
 const review=!entry?button('catalog-review',t('整理已收录分类','Review catalog')):'';
 const actions=(canSelect||selection.size?organizeBar('assign',canSelect):'')+review;
 const start=(mediaPage-1)*mediaPageSize+1;
 const total=files.length;
 const range=total?`${start}–${start+items.length-1} / ${total}`:'0 / 0';
 const toolbar=`<div class="media-results-bar"><div class="actions">${actions}</div>
   <div class="media-page-tools" role="group" aria-label="${t('分页设置','Page controls')}">
     ${mediaPager(pages)}
     <div class="media-page-summary">
       ${mediaPageSizePicker()}
       <span class="media-range" role="status" data-range-width="${total}–${total} / ${total}"><span>${range}</span></span>
     </div>
   </div></div>`;
 if(!items.length){
   const message=entry?.entry_id===favoritesEntryID&&!entry.items.length?t('暂无收藏','No favorites yet')
     :!db.assets.length?t('暂无已收录媒体，可在片源管理中收录。','Add media from Sources to start your library.')
     :displayedAvailability()==='online'?t('没有匹配的在线媒体','No matching online media')
     :displayedAvailability()==='offline'?t('没有匹配的离线媒体','No matching offline media')
     :t('没有匹配的媒体','No matching media');
   return toolbar+`<p class="empty media-results-empty" role="status">${esc(message)}</p>`;
 }
 const rows=mediaResultMarkup(items,entry);
 return toolbar+`
   <section id="mediaResults" class="${mediaLayout==='card'?'series-list':''}">${rows}</section>
   ${pages>1?`<div class="media-pagination-bottom">${mediaPager(pages)}</div>`:''}`;
}
function mediaRows(entry){
 const availability=displayedAvailability();
 const rows=(entry?.items||db.assets).filter(asset=>onMediaDisk(asset)&&
   (availability==='all'||(asset.status==='online')===(availability==='online')));
 const inCurrentPath=entry&&matched(...mediaPath(entry).map(node=>node.title));
 const hasQuery=Boolean(el('search').value.trim());
 const results=rows.filter(asset=>{
   const tags=mediaTag||hasQuery?assetTags(asset):[];
   if(mediaTag&&!tags.includes(mediaTag))return false;
   if(!hasQuery||inCurrentPath)return true;
   const path=Array.isArray(asset.browse_path)?asset.browse_path.flatMap(part=>[part?.title,part?.title_zh,part?.title_en]):[];
   return matched(mediaTitle(asset),asset.title,...librarySerials(asset).flatMap(id=>[id,id.replace('-','')]),
     asset.series_title,asset.work_title,asset.metadata?.work_title,
     asset.relative_path,volume(asset),asset.metadata?.legacy_frame?.collection,asset.episode_number,asset.sequence_number,
     ...path,...Object.values(asset.localized_titles||{}),...tags);
 });
 if(entry?.entry_id===xOverviewID){
   const authors=new Map(entry.children.map((author,index)=>[author.entry_id,index]));
   const authorRank=asset=>authors.get(xOverviewID+'/'+encodeURIComponent(asset.browse_path?.[1]?.id||''))??authors.size;
   results.sort((a,b)=>authorRank(a)-authorRank(b)||downloadedAt(b)-downloadedAt(a));
 }else if(entry?.entry_id.startsWith(xOverviewID+'/')){
   results.sort((a,b)=>downloadedAt(b)-downloadedAt(a));
 }else if(entry?.kind==='series'||entry?.kind==='collection'){
   results.sort((a,b)=>(seasonNumber(a)??-1)-(seasonNumber(b)??-1)||
     (a.episode_number??a.sequence_number??Infinity)-(b.episode_number??b.sequence_number??Infinity));
 }
 return results;
}
function downloadedAt(asset){
 const time=Date.parse(asset.metadata?.timestamps?.downloaded_at??asset.timestamps?.downloaded_at??'');
 return Number.isFinite(time)?time:0;
}
function mediaFileNumber(asset){
 if(numbered(asset)){
   const season=seasonNumber(asset),episode=asset.episode_number;
   return season===null?t(`第 ${episode} 集`,`Episode ${episode}`)
     :t(`第 ${season} 季 · 第 ${episode} 集`,`Season ${season}, episode ${episode}`);
 }
 return collectionNumbered(asset)?t(`第 ${asset.sequence_number} 项`,`Item ${asset.sequence_number}`):'';
}
function mediaFileContext(asset,entry){
 const leaf=Array.isArray(asset.browse_path)?asset.browse_path.at(-1):null;
 const context=leaf?t(leaf.title_zh||leaf.title,leaf.title_en||leaf.title)
   : asset.series_title||asset.work_title||asset.metadata?.work_title;
 return context&&context!==entry?.title&&context!==mediaTitle(asset)?context:'';
}
function empty(text){return `<p class="empty">${esc(text)}</p>`}
function check(a){return `<input type="checkbox" data-select="${esc(a.asset_uuid||a.candidate_id)}" aria-label="${esc(mediaTitle(a))}" ${selection.has(a.asset_uuid||a.candidate_id)?'checked':''}>`}
function candidateRow(a){
 const drag=canDragForPlayback(a)?playbackDragAttributes(a.candidate_id):'';
 return `<div class="row">${check(a)}<div class="desc" ${drag}><b>${esc(mediaTitle(a))}</b><small title="${esc(a.relative_path)}">${esc([volume(a),a.relative_path].join(' · '))}</small></div></div>`;
}
function connectionStatus(state){
 const label=esc(state==='online'?t('在线','Online'):statusText[state]||state);
 if(state!=='online'&&state!=='offline')return `<span class="status ${esc(state)}">${label}</span>`;
 const lines=state==='online'
   ? '<path d="m10 13 4-4m-5 2-2 2a3.5 3.5 0 0 0 5 5l3-3m0-2 2-2a3.5 3.5 0 0 0-5-5l-3 3"/>'
   :'<path d="m8 13-1 1a3.5 3.5 0 0 0 5 5l1-1m3-7 1-1a3.5 3.5 0 0 0-5-5l-1 1M4 4l16 16"/>';
 return `<span class="connection-state ${esc(state)}" role="img" aria-label="${label}" title="${label}"><svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">${lines}</svg></span>`;
}
function mediaIsOnline(asset){return asset.status==='online'&&!asset.legacy_pending}
function mediaFile(a,number='',context=''){
 const legacy=a.legacy_pending===true;
 const {sources,technical}=assetDetails(a);
 const saved=a.is_favorite===true;
 const favoriteLabel=saved?t('取消收藏','Remove from favorites'):t('收藏','Add to favorites');
 const favorite=`<button type="button" ${window.moraFrozen?'disabled':''} class="media-favorite" data-action="set-favorite" data-asset-id="${esc(a.asset_uuid)}"
   aria-pressed="${saved}" aria-label="${esc(favoriteLabel+' · '+mediaTitle(a))}" title="${esc(favoriteLabel)}">${saved?'★':'☆'}</button>`;
 const image=isMediaImage(a);
 const openLabel=image?t('预览','Preview'):t('播放','Play');
 const name=mediaTitle(a),title=esc(name);
 const available=mediaIsOnline(a);
 let action='';
 if(!available&&mediaPlaybackKind(a)==='video'){
   action=button('media-details','',a.asset_uuid,'media-open',false,`${t('查看详情','View details')} ${name}`);
 }else if(!legacy){
   action=button('play','',a.asset_uuid,'media-open',!available,`${openLabel} ${name}`,canDragForPlayback(a));
 }
 const selected=legacy?'':check(a);
 const label=number?`<b class="episode-number">${esc(number)}</b>`:'';
 const summary=[context,...sources,mediaFileExtension(a).toUpperCase(),...technical].filter(Boolean).join(' · ');
 const metadataTip=mediaLayout==='card'?[summary,a.relative_path].filter(Boolean).join('\n'):a.relative_path;
 const description=`<b title="${title}">${title}</b><small title="${esc(metadataTip)}">${esc(summary)}</small>`;
 const status=connectionStatus(a.status);
 if(mediaLayout==='list')return `<div class="row media-item" data-asset-id="${esc(a.asset_uuid)}">${selected}${label}<div class="desc">${description}</div>${status}${favorite}${action}</div>`;
 const caption=esc(context||sources[0]||'');
 const coverFacts=(context?sources:sources.slice(1)).concat(technical).filter(Boolean).join(' · ');
 return `<article class="media-file-card media-item" data-asset-id="${esc(a.asset_uuid)}">${mediaPoster(a,name)}${label}
   <div class="desc">
     <div class="media-original-details">${description}</div>
     <div class="media-lettered-details">
       ${caption?`<b title="${caption}">${caption}</b>`:''}
       ${coverFacts?`<small title="${esc(metadataTip)}">${esc(coverFacts)}</small>`:''}
     </div>
   </div>
   <div class="media-file-actions">${selected}${status}${favorite}</div>${action}</article>`;
}
function organizeBar(kind,canSelect=true){
 const n=selection.size,adopting=kind==='adopt';
 const selectText=adopting?t('选择当前结果','Select results'):t('选择本页','Select this page');
 const editText=adopting?t(`收录所选 (${n})`,`Add selected (${n})`):t(`整理所选 (${n})`,`Organize selected (${n})`);
 return `<div class="toolbar">${button('all',selectText,'','',!canSelect)}${button('edit',editText,'','primary',!n)}</div>`;
}
function mediaDetailsText(text){
 // WebKit treats drags starting on an <a href> as link activations, even with draggable=false.
 return String(text??'').split(/(https?:\/\/[^\s<>"“”，。！？、；（）【】]+)/i).map((part,index)=>{
   const label=esc(part);
   if(index%2===0)return label;
   let url;
   try{url=new URL(part)}catch{return label}
   if(!url.hostname||url.username||url.password)return label;
   return `<span role="link" tabindex="0" data-media-url="${esc(url.href)}" title="${t('在浏览器中打开','Open in browser')}">${label}</span>`;
 }).join('');
}
let mediaDetailsRequest=0;
async function showMediaDetails(id){
 const asset=db.assets.find(item=>item.asset_uuid===id);
 if(!asset)return;
 const meta=asset.metadata||{}, legacy=asset.legacy_pending?meta.legacy_frame:null;
 const file={...(meta.file||{}),...(asset.file||{})};
 const tech={...(meta.technical||{}),...(asset.technical||{})};
 const sources=Array.isArray(asset.sources)?asset.sources:(Array.isArray(meta.sources)?meta.sources:[]);
 const title=mediaTitle(asset);
 const video=mediaPlaybackKind(asset)==='video',online=mediaIsOnline(asset);
 const duration=tech.duration_hms||((tech.duration_seconds>0)?t(`${Math.round(tech.duration_seconds)} 秒`,`${Math.round(tech.duration_seconds)} s`):'');
 const sourceDetails=sources.map(source=>source?.source_url||source?.post_title||source?.platform).filter(Boolean).join('\n');
 const facts=[
   [t('片库编号','Library ID'),librarySerials(asset).join('\n')],
   [t('磁盘','Disk'),volume(asset)],
   [t('旧片源','Original source'),legacy?.collection],
   [t('文件位置','File location'),asset.relative_path||file.path],
   [t('原始标题','Original title'),asset.title===title?'':asset.title],
   [t('文件大小','Size'),Number.isFinite(file.bytes)?bytes(file.bytes):''],
   [t('时长','Duration'),duration],
   [t('分辨率','Resolution'),tech.width&&tech.height?`${tech.width} × ${tech.height}`:''],
   [t('格式','Format'),tech.container_description||tech.container||mediaFileExtension(asset).toUpperCase()],
   [t('状态','Status'),video&&['online','offline'].includes(asset.status)?'':statusText[asset.status]||asset.status],
   [t('归档时间','Archived'),asset.timestamps?.downloaded_at||asset.timestamps?.recorded_at||meta.timestamps?.downloaded_at||meta.timestamps?.recorded_at],
   [t('来源','Source'),sourceDetails],
 ].filter(([,value])=>typeof value==='string'&&value.trim());
 const dialog=el('mediaDetails'), request=++mediaDetailsRequest;
 const isCurrent=()=>dialog.open&&request===mediaDetailsRequest;
 if(video)dialog.dataset.availability=online?'online':'offline';
 else delete dialog.dataset.availability;
 const availability=el('mediaDetailsAvailability');
 availability.hidden=!video;
 availability.textContent=online?t('在线视频','Online video'):t('离线视频','Offline video');
 el('mediaDetailsTitle').innerHTML=mediaDetailsText(title);
 el('mediaDetailsFields').innerHTML=facts.map(([label,value])=>`<dt>${esc(label)}</dt><dd>${mediaDetailsText(value)}</dd>`).join('');
 el('mediaDetailsLinkError').textContent='';
 const original=el('mediaDetailsOriginal'),originalStatus=el('mediaDetailsOriginalStatus');
 el('mediaDetailsFrame').hidden=!video;
 original.hidden=!online;
 if(window.moraEmbedded){original.hidden=!asset.thumbnail;original.textContent=t('查看缓存封面','View cached cover')}
 original.disabled=false;
 originalStatus.textContent='';
 const openFrame=async(control,allowCachedThumbnail)=>{
   control.disabled=true;
   try{
     const opened=await rpc('openVideoOriginalFrame',{id,title,allowCachedThumbnail});
     const unavailable=allowCachedThumbnail?t('暂无可查看的封面缓存。','No cached cover is available.')
       :t('原视频可读取后即可提取原图。','The original frame can be extracted when the video is readable.');
     if(isCurrent())originalStatus.textContent=opened?'':unavailable;
   }catch(error){
     if(isCurrent())originalStatus.textContent=error.message||String(error);
   }finally{
     if(isCurrent())control.disabled=false;
   }
 };
 original.onclick=()=>openFrame(original,!!window.moraEmbedded);
 const image=el('mediaDetailsImage'),previewArea=el('mediaDetailsPreview');
 const cover=el('mediaDetailsCoverAction'),placeholder=el('mediaDetailsPlaceholder');
 previewArea.hidden=!video;
 cover.hidden=!video;
 cover.disabled=false;
 placeholder.hidden=!video;
 const coverLabel=online?t('播放视频','Play video'):t('查看封面大图','Enlarge cover');
 cover.ariaLabel=coverLabel;cover.title=coverLabel;
 cover.onclick=()=>{
   if(!online){void openFrame(cover,true);return}
   if(busy)return;
   dialog.close();
   playLibraryItem(id);
 };
 image.hidden=true;image.removeAttribute('src');image.alt=t('视频封面','Video cover');
 dialog.showModal();
 try{
   let preview=await readLocalMediaPoster(asset);
   if(!isCurrent())return;
   if(!preview&&legacy?.thumbnail_cached){
     preview=mediaPosterImageData(await rpc('legacy_thumbnail',{id:legacy.id}));
   }
   if(!preview||!isCurrent())return;
   image.src=preview;
   await image.decode();
   if(!isCurrent())return;
   rememberMediaPoster(mediaPosterKey(asset),preview);
   placeholder.hidden=true;
   image.hidden=false;previewArea.hidden=false;
 }catch{}
}
function sourceVolume(vol){
 const cached=vol.legacy_pending_count;
 const detail=cached>0?[t(`${cached} 条旧记录待迁移`,`${cached} cached records awaiting migration`),...(vol.legacy_collections||[])].join(' · '):'';
 const action=db.assets.some(asset=>asset.volume_id===vol.volume_id)?button('show-library-volume',t('查看媒体','View media'),volumeKey(vol)):'';
 return `<div class="row"><div class="desc"><b>${vol.kind==='local'?esc(t('本机磁盘','This Mac'))+' · ':''}${esc(vol.label)}</b>${detail?`<small>${esc(detail)}</small>`:''}</div>
   ${connectionStatus(vol.online?'online':'offline')}${action}</div>`;
}
function sourceView(){const cs=visibleRows();return `<div class="head"><div><h1>${sourceTitle}</h1><p>${t('扫描目录中的视频、音频和图片，勾选后收录。更新会核对已收录文件的位置。','Scan videos, audio and images in a folder, then choose what to add. Rescanning checks the locations of files already in the library.')}</p></div><div class="actions">${button('scan',t('选择目录并扫描…','Scan a folder…'),'','primary')}${button('rescan',t('更新已登记目录','Rescan folders'))}</div></div>
<section id="scanPanel" hidden>
  <div class="scan-head"><b id="scanPhase" role="status"></b><div class="actions">
    <button type="button" id="scanStop" data-action="stop-scan" hidden>${t('停止扫描','Stop scan')}</button>
    <button type="button" id="scanSave" class="primary" data-action="save-scan" hidden>${t('保存已完成','Save completed')}</button>
    <button type="button" id="scanDiscard" data-action="discard-scan" hidden>${t('丢弃本次结果','Discard results')}</button>
  </div></div>
  <progress id="scanBar" aria-label="${t('扫描进度','Scan progress')}"></progress><small id="scanFile"></small>
</section>
<h3>${t('磁盘','Disks')}</h3>${db.volumes.map(sourceVolume).join('')||empty(t('尚未登记磁盘','No registered disks'))}
<h3>${t('新发现','Discovered files')} (${cs.length})</h3>${aiToolbar(cs)}${organizeBar('adopt')}${cs.map(candidateRow).join('')||empty(t('没有待收录的文件','No files awaiting review'))}`}
function visibleRows(){
 if(tab==='sources')return db.candidates.filter(a=>matched(mediaTitle(a),a.relative_path,volume(a)));
 return tab==='media'?mediaRows(findLibraryEntry(seriesID)):[];
}
async function refresh(background=false){
 const request=++snapshotRequest;
 const args=standaloneSources?{include_source_disks:true}:window.moraEmbedded&&background===true&&classicKey?{known:classicKey}:{};
 const result=await rpc('snapshot',args);
 if(request!==snapshotRequest||result?.unchanged)return;
 if(!result||!Array.isArray(result.assets)||!Array.isArray(result.volumes)||!Array.isArray(result.series)||!Array.isArray(result.candidates))throw Error(t('Frame 服务版本不匹配','Incompatible Frame service'));
 classicKey=result.viewKey||'';
 const cloudVolumes=new Set(result.volumes.filter(volume=>volume.kind==='cloud').map(volume=>volume.volume_id));
 const localMedia=row=>row.location?.kind!=='cloud'&&!cloudVolumes.has(row.volume_id);
 const assets=result.assets.filter(localMedia);
 const localSeries=new Set(assets.map(asset=>asset.series_uuid));
 const library={assets,volumes:result.volumes.filter(volume=>!cloudVolumes.has(volume.volume_id)),
   series:result.series.filter(series=>localSeries.has(series.series_uuid)),candidates:result.candidates.filter(localMedia)};
 const postersChanged=updateLocalPosterRevision(result.video_poster_revision);
 const signature=JSON.stringify(library);
 if(loaded&&signature===lastSnapshot){
   if(postersChanged&&tab==='media'){
     if(frameClient&&frameView==='v2')frameClient.invalidatePosters();
     else observeMediaPosters(el('view'));
   }
   return;
 }
 let position=standaloneSources?null:pendingPosition||(loaded?browsingPosition():null);
 lastSnapshot=signature;closeMediaContextMenu();db=library;mediaCatalog=buildMediaCatalog();loaded=true;
 if(mediaVolume&&!mediaDisk())mediaVolume='';
 if(mediaTag&&!mediaCatalog.tags.includes(mediaTag))mediaTag='';
 const valid=new Set([...db.assets.map(a=>a.asset_uuid),...db.candidates.map(a=>a.candidate_id)]);
 selection=new Set([...selection].filter(id=>valid.has(id)));
 if(tab==='cloud')return;
 if(seriesID&&!findLibraryEntry(seriesID)){
   seriesID=null;mediaPage=1;el('search').value='';position={scrollY:0};
 }
 if(!standaloneSources&&pendingPosition)expandMediaPath(findLibraryEntry(seriesID));
 draw();
 if(!standaloneSources){
   applyPosition(position);
   if(position&&tab==='media')revealSelectedMediaNode();
 }
}
function paintClassicFavorite(id,selected){
 const asset=db.assets.find(a=>a.asset_uuid===id);
 if(!asset)return;
 asset.is_favorite=selected;
 const favorites=findLibraryEntry(favoritesEntryID);
 favorites.items=db.assets.filter(a=>a.is_favorite===true);
 const counter=el('mediaTree').querySelector('.media-favorite-count');
 if(counter)counter.textContent=favorites.items.length;
 mediaTreeMarkup='';
 const button=el('view').querySelector('.media-favorite[data-asset-id="'+CSS.escape(id)+'"]');
 if(button){
  button.textContent=selected?'★':'☆';
  button.setAttribute('aria-pressed',String(selected));
  button.title=selected?t('取消收藏','Remove from favorites'):t('收藏','Add to favorites');
  button.setAttribute('aria-label',button.title+' · '+mediaTitle(asset));
 }
}
async function operation(fn, progress=t('处理中…','Working…')){
 if(busy)return;
 busy=true;
 document.body.classList.add('busy');
 el('view').inert=true;
 el('refresh').disabled=true;
 notice();
 const timer=setTimeout(()=>{if(el('notice').hidden)notice(progress)},300);
 try{
   const message=await fn();
   notice(message||'');
 }catch(error){
   notice(error?.message||String(error));
 }finally{
   clearTimeout(timer);
   busy=false;
   document.body.classList.remove('busy');
   el('view').inert=false;
   el('refresh').disabled=false;
 }
}
let scanJob={phase:'idle'}, scanActionPending=false, scanWarning='', scanRead=null, scanTimer;
const scanWorking=()=>['enumerating','hashing','stopping','saving'].includes(scanJob.phase);
const scanning=()=>scanWorking()||scanJob.phase==='stopped';
function bytes(n){
 const units=['B','KiB','MiB','GiB','TiB'];let i=0;
 while(n>=1024&&i<units.length-1){n/=1024;i++}
 return (i?n.toFixed(1):String(n))+' '+units[i];
}
function paintScan(){
 const panel=el('scanPanel');if(!panel)return;
 for(const b of el('view').querySelectorAll('[data-action=scan],[data-action=rescan]'))b.disabled=scanActionPending||scanning();
 const {phase,found,done,filename,file_size,file_bytes,candidates,issues,metadata_ready}=scanJob;
 panel.hidden=phase==='idle'&&!scanWarning;
 if(panel.hidden)return;
 let label='',detail='';
 if(phase==='enumerating')label=t(`正在查找媒体文件 · 已找到 ${found} 个`,`Finding media · ${found} found`);
 if(phase==='hashing'){
   label=t(`正在校验 · 已完成 ${done} / ${found} 个文件`,`Verifying media · ${done} / ${found} files done`);
   if(filename)detail=`${filename} · ${bytes(file_bytes)} / ${bytes(file_size)}`;
 }
 if(phase==='stopping')label=t('正在停止扫描…','Stopping scan…');
 if(phase==='stopped'){
   label=t(`扫描已停止 · ${metadata_ready} 个文件已完成校验`,`Scan stopped · ${metadata_ready} files verified`);
   if(!metadata_ready)detail=t('本次没有可保存的结果。','There are no completed results to save.');
 }
 if(phase==='saving')label=t(`正在保存扫描结果 · ${done} / ${found}`,`Saving scan results · ${done} / ${found}`);
 if(phase==='complete')label=t(`扫描完成 · 检查 ${done} 个文件，发现 ${candidates} 个候选`,`Scan complete · ${done} files checked, ${candidates} candidates`)+(issues?t(`，${issues} 项需核对`,`, ${issues} need review`):'');
 if(phase==='partial_saved')label=t(`已保存部分扫描结果 · ${candidates} 个待收录`,`Partial scan saved · ${candidates} awaiting review`)+(issues?t(`，${issues} 项需核对`,`, ${issues} need review`):'');
 if(phase==='discarded')label=t('已丢弃本次扫描结果','Scan results discarded');
 if(phase==='failed')label=t('扫描未完成 · ','Scan failed · ')+(scanJob.error||'');
 const heading=el('scanPhase'),info=el('scanFile'),bar=el('scanBar');
 if(heading.textContent!==label)heading.textContent=label;
 detail=scanWarning||detail;
 if(info.textContent!==detail){info.textContent=detail;info.title=detail}
 const stop=el('scanStop'),save=el('scanSave'),discard=el('scanDiscard');
 stop.hidden=!['enumerating','hashing','stopping'].includes(phase);
 stop.disabled=scanActionPending||phase==='stopping';
 save.hidden=discard.hidden=phase!=='stopped';
 save.disabled=scanActionPending||!metadata_ready;
 discard.disabled=scanActionPending;
 bar.hidden=!scanWorking();
 if(phase==='enumerating')bar.removeAttribute('value');
 else if(scanWorking()){bar.max=found||1;bar.value=done+(filename&&file_size?Math.min(file_bytes/file_size,1):0)}
}
function scheduleScanRead(delay){
 clearTimeout(scanTimer);
 if(tab==='sources'&&!document.hidden&&(scanWorking()||scanWarning))scanTimer=setTimeout(readScan,delay);
}
function showScan(job){
 if(!job||!['idle','enumerating','hashing','stopping','stopped','saving','complete','partial_saved','discarded','failed'].includes(job.phase))throw Error(t('无法读取扫描进度','Scan status unavailable'));
 const before=scanJob;scanJob=job;scanWarning='';paintScan();
 if(['complete','partial_saved','failed'].includes(job.phase)&&(before.id!==job.id||before.phase!==job.phase)&&tab==='sources'){
   refresh().catch(error=>{if(tab==='sources'){scanWarning=error.message||String(error);paintScan()}});
 }
}
async function readScan(){
 if(scanRead||scanActionPending||tab!=='sources'||document.hidden)return;
 const token={};scanRead=token;
 try{const job=await rpc('scan_status');if(scanRead===token)showScan(job)}
 catch(error){if(scanRead===token){scanWarning=error.message||String(error);paintScan()}}
 finally{if(scanRead===token){scanRead=null;scheduleScanRead(scanWarning?2000:800)}}
}
async function updateScan(action){
 if(scanActionPending)return;
 scanActionPending=true;scanRead=null;scanWarning='';paintScan();
 try{
   const job=await action();
   if(job)showScan(job);
 }catch(error){scanWarning=error.message||String(error);paintScan()}
 finally{scanActionPending=false;paintScan();scheduleScanRead(scanWarning?1500:150)}
}
function startScan(pickDirectory){
 if(scanning())return;
 return updateScan(async()=>{
   const path=pickDirectory?await rpc('pickFolder'):null;
   if(pickDirectory&&!path)return;
   return rpc('start_scan',pickDirectory?{path}:{});
 });
}
function proposeNo(title){const xs=[...String(title).matchAll(/第\s*([0-9]{1,4})\s*集|(?:^|[\s._-])(?:S01)?E([0-9]{1,4})(?![0-9])/gi)];return xs.length===1?Number(xs[0][1]||xs[0][2])||'':''}
function editableRows(){return visibleRows().filter(a=>!a.legacy_pending)}
function canDragForPlayback(row){
 const available=row.candidate_id?db.volumes.some(v=>v.volume_id===row.volume_id&&v.online):mediaIsOnline(row);
 return available&&['video','audio'].includes(mediaPlaybackKind(row));
}
function playbackDragAttributes(id){return `draggable="true" data-playback-drag="${esc(id)}"`}
let playbackDragTicket='';
function endPlaybackDrag(){
 if(!playbackDragTicket)return;
 const ticket=playbackDragTicket;
 playbackDragTicket='';
 el('playbackDragBadge')?.remove();
 rpc('endPlaybackDrag',{ticket}).catch(()=>{});
}
el('view').addEventListener('dragstart',event=>{
 const id=event.target.closest('[data-playback-drag]')?.dataset.playbackDrag;
 if(!id||!event.dataTransfer)return;
 const selected=selection.has(id);
 const rows=visibleRows().filter(row=>{
   const key=row.candidate_id||row.asset_uuid;
   return (selected?selection.has(key):key===id)&&canDragForPlayback(row);
 });
 if(!rows.length){event.preventDefault();return}
 beginLibraryDrag(event,rows);
});
function beginLibraryDrag(event,rows){
 // Only the opaque ticket leaves WebKit. Titles and IDs stay in the app.
 const ticket='mora-queue:'+crypto.randomUUID();
 playbackDragTicket=ticket;
 event.dataTransfer.effectAllowed='copy';
 event.dataTransfer.setData('text/plain',ticket);
 const badge=document.createElement('div');
 badge.id='playbackDragBadge';
 badge.textContent=t(`播放 · ${rows.length} 项`,`Play · ${rows.length} items`);
 document.body.append(badge);
 event.dataTransfer.setDragImage(badge,12,15);
 rpc('beginPlaybackDrag',{ticket,ids:rows.map(row=>row.candidate_id||row.asset_uuid),titles:rows.map(mediaTitle)})
   .catch(()=>{if(playbackDragTicket===ticket)endPlaybackDrag()});
}
document.addEventListener('dragend',endPlaybackDrag,true);
window.addEventListener('pagehide',endPlaybackDrag);
function beginEdit(chosen){const items=chosen||editableRows().filter(a=>selection.has(a.asset_uuid||a.candidate_id));if(!items.length)return;
 const group=el('group'),groups=editions();editing={items,adopting:tab==='sources',newID:crypto.randomUUID()};el('formError').textContent='';
 el('formTitle').textContent=editing.adopting?t('收录到片库','Add to library'):t('整理系列和集号','Organize series and episodes');
 group.innerHTML=`<option value="">${t('单个文件','Individual file')}</option>`+groups.map(s=>`<option value="${esc(s.series_uuid)}">${esc(s.title)} · ${esc(s.expected_episode_count||'?')} · ${esc(s.series_uuid.slice(0,8))}</option>`).join('')+`<option value="new">${t('新建系列或不同分集版本…','New series or edition…')}</option>`;
 const ids=new Set(items.map(a=>a.series_uuid));group.value=ids.size===1&&items[0].series_uuid&&groups.some(s=>s.series_uuid===items[0].series_uuid)?items[0].series_uuid:'';
 el('seriesName').value='';el('expected').value='';el('assignRows').innerHTML=items.map((a,i)=>`<div class="row"><div class="desc"><b>${esc(mediaTitle(a))}</b><small>${esc(a.relative_path)}</small></div><input aria-label="${esc(t('集号','Episode number'))}" data-idx="${i}" type="number" min="1" max="10000" step="1" placeholder="${t('待确认','Unknown')}" value="${esc(a.episode_number??proposeNo(mediaTitle(a)))}"></div>`).join('');
 updateForm();el('organize').showModal()}
function updateForm(){const v=el('group').value;el('seriesFields').hidden=v!=='new';el('assignRows').querySelectorAll('input').forEach(i=>i.hidden=!v)}
async function save(e){e.preventDefault();if(!editing||busy)return;const draft=editing,group=el('group').value;const existing=db.series.find(s=>s.series_uuid===group);
 const name=(group==='new'?el('seriesName').value:existing?.title||'').trim(),count=group==='new'?Number(el('expected').value)||null:existing?.expected_episode_count||null;
 const inputs=[...el('assignRows').querySelectorAll('input')],episodes=inputs.map(i=>group&&i.value?Number(i.value):null);
 if(group&&!name){el('formError').textContent=t('请填写系列名称','Enter a series title');return}
 if(episodes.some(n=>n!==null&&(!Number.isInteger(n)||n<1||n>10000||(count&&n>count)))){el('formError').textContent=t('集号超出系列范围','An episode number is out of range');return}
 busy=true;el('save').disabled=true;el('cancel').disabled=true;const done=new Set();try{for(let i=0;i<draft.items.length;i++){const a=draft.items[i];const id=draft.adopting?a.candidate_id:a.asset_uuid;
 const params=draft.adopting?{candidate_id:id}:{asset_uuid:id};Object.assign(params,{series_uuid:group==='new'?draft.newID:group||null,series_title:name||null,expected_episode_count:count,episode_number:episodes[i]});
 const value=await rpc(draft.adopting?'adopt':'assign',params);
 if(['conflict','missing','offline','permission_denied'].includes(value?.status))throw Error(statusText[value.status]);
 done.add(id);selection.delete(id);el('save').textContent=`${done.size} / ${draft.items.length}`}
 }catch(error){notice(t(`完成 ${done.size} 项。`,`${done.size} saved. `)+(error.message||error))}finally{editing=null;el('organize').close();busy=false;el('save').disabled=false;el('cancel').disabled=false;el('save').textContent=t('保存','Save');try{await refresh()}catch(error){notice(error.message||String(error))}}}
function sequence(id){const a=db.assets.find(x=>x.asset_uuid===id);if(!a||a.status!=='online')throw Error(t('文件不可用','File unavailable'));
 const playableAssets=db.assets.filter(row=>!isMediaImage(row));
 const next=[id];if(a.series_uuid&&numbered(a)){const episodes=new Map(),season=seasonNumber(a);for(const x of playableAssets){if(x.series_uuid===a.series_uuid&&seasonNumber(x)===season&&numbered(x)&&x.episode_number>a.episode_number&&x.status==='online'&&!episodes.has(x.episode_number))episodes.set(x.episode_number,x.asset_uuid)}for(let n=a.episode_number+1;episodes.has(n);n++)next.push(episodes.get(n))}else if(a.series_uuid&&collectionNumbered(a)){const entries=new Map();for(const x of playableAssets){if(x.series_uuid===a.series_uuid&&collectionNumbered(x)&&x.sequence_number>a.sequence_number&&x.status==='online'&&!entries.has(x.sequence_number))entries.set(x.sequence_number,x.asset_uuid)}for(let n=a.sequence_number+1;entries.has(n);n++)next.push(entries.get(n))}
 return next}
function playLibraryItem(id){
 return operation(async()=>{
   const asset=db.assets.find(row=>row.asset_uuid===id);
   if(asset&&isMediaImage(asset)){await rpc('openImage',{id,title:mediaTitle(asset)});return}
   const ids=sequence(id);
   const titles=ids.map(key=>mediaTitle(db.assets.find(row=>row.asset_uuid===key)));
   await rpc('openSequence',{ids,titles});
 });
}
function redrawMedia(focusSelector){
 draw();window.scrollTo(0,0);rememberPosition();
 if(focusSelector)el('view').querySelector(focusSelector)?.focus({preventScroll:true});
}
function goToMediaPage(page){
 if(tab!=='media'||!Number.isSafeInteger(page)||page<1||page===mediaPage)return;
 mediaPage=page;
 redrawMedia('[data-media-page]');
}
let libraryVolumeRequest=0;
async function openMainLibraryVolume(id){
 if(standaloneSources)return;
 const requested=typeof id==='string'?id.trim():'';
 if(!requested){notice(t('没有指定磁盘','No library disk was specified'));return}
 const request=++libraryVolumeRequest,ownsLoading=!loading;
 if(ownsLoading)loading=true;
 try{
   // A source scan or adoption can have registered a volume since the last
   // snapshot. Refresh before resolving the event so the main window sees it.
   await refresh();
   if(request!==libraryVolumeRequest)return;
   const volumeEntry=db.volumes.find(value=>value.volume_id===requested||volumeKey(value)===requested);
   if(!volumeEntry){
     notice(t('该磁盘已不存在或尚未登记','This disk no longer exists or has not been registered'));
     return;
   }
   if(frameClient&&frameView==='v2'){
     if(tab!=='media')navigateLibrary('media');
     frameClient.volume(volumeEntry.volume_id);
     return;
   }
   mediaTag='';
   if(mediaAvailability!=='all')mediaAvailability=volumeEntry.online===false?'offline':'online';
   navigateLibrary('media',null,volumeKey(volumeEntry));
 }catch(error){
   if(request===libraryVolumeRequest)notice(error?.message||String(error));
 }finally{
   if(ownsLoading)loading=false;
 }
}
window.addEventListener('mora-show-library-volume',event=>{
 openMainLibraryVolume(event.detail?.id);
});
el('mediaSidebar').addEventListener('contextmenu',e=>{
 e.preventDefault();
 const target=e.target.closest('.media-tree-link')||e.target.closest('.media-tree-row')?.querySelector('.media-tree-link');
 if(!target||busy){closeMediaContextMenu();return}
 showMediaContextMenu(target,e.clientX,e.clientY);
});
el('view').addEventListener('contextmenu',event=>{
 closeMediaContextMenu();
 const cloudItem=event.target.closest('#cloudItems [data-cloud-kind]');
 if(cloudItem){
   const {cloudKind,cloudId}=cloudItem.dataset;
   if(cloudKind!=='folder'&&cloudKind!=='image')return;
   event.preventDefault();
   if(busy||cloud.action)return;
   if(cloudKind==='folder')void showCloudFolderMenu(cloudId,event.clientX,event.clientY);
   else showItemMenu(cloudId,{'copy-image':true},event);
   return;
 }
 const item=event.target.closest('#mediaResults .media-item');
 if(!item)return;
 event.preventDefault();
 if(busy)return;
 const asset=db.assets.find(row=>row.asset_uuid===item.dataset.assetId);
 if(!asset)return;
 const available=mediaIsOnline(asset),kind=mediaPlaybackKind(asset);
 const actions={reveal:available,details:true,play:available&&!!kind};
 if(kind==='image')actions['copy-image']=available;
 showItemMenu(asset.asset_uuid,actions,event);
});
itemMenu.addEventListener('click',event=>{
 const button=event.target.closest('button:enabled');
 const id=itemMenu.dataset.assetId;
 if(!button||!id)return;
 closeMediaContextMenu();
 switch(button.dataset.itemAction){
 case 'reveal':operation(()=>rpc('revealLibraryFile',{id}).then(()=>''));break;
 case 'details':showMediaDetails(id);break;
 case 'play':playLibraryItem(id);break;
 case 'copy-image':
   operation(()=>rpc(tab==='cloud'?'copyCloudImage':'copyLibraryImage',{id}).then(()=>t('图片已复制','Image copied')),
     t('正在复制图片…','Copying image…'));
   break;
 }
});
window.addEventListener('scroll',closeMediaContextMenu,{capture:true,passive:true});
window.addEventListener('resize',closeMediaContextMenu);
window.addEventListener('blur',closeMediaContextMenu);
for(const menu of [folderMenu,itemMenu])menu.addEventListener('contextmenu',e=>e.preventDefault());
document.addEventListener('pointerdown',e=>{if(activeMenu&&!activeMenu.contains(e.target))closeMediaContextMenu()});
folderMenu.addEventListener('click',e=>{
 const button=e.target.closest('button:enabled');
 if(!button||!folderMenuState)return;
 const {select}=folderMenuState;
 folderMenuState=null;
 closeMediaContextMenu();
 select(button.dataset.contextAction);
});
document.addEventListener('keydown',e=>{
 if(!activeMenu)return;
 if(e.key==='Escape'||e.key==='Tab'){closeMediaContextMenu();return}
 if(e.key==='ArrowDown'||e.key==='ArrowUp'){
   const enabled=[...activeMenu.querySelectorAll('button:enabled')];
   if(enabled.length){
     const index=enabled.indexOf(document.activeElement),step=e.key==='ArrowDown'?1:-1;
     enabled[(index+step+enabled.length)%enabled.length].focus({preventScroll:true});
   }
   e.preventDefault();
 }
});
document.addEventListener('click',e=>{
 const b=e.target.closest('[data-action],[data-tab]');if(!b)return;
 const {action,id}=b.dataset;
 if(action==='open-settings'||action==='ai-settings'){
   rememberPosition();
   const pane=action==='ai-settings'?'library':id;
   rpc('openSettings',{pane,expandAI:action==='ai-settings'}).catch(error=>notice(error.message||String(error)));
   return;
 }
 if(busy)return;
 if(b.dataset.tab){
   if(frameClient){
     const previous=frameView;
     frameView=b.dataset.tab;
     const page=frameView==='v2'?'media':frameView;
     if(tab!==page)navigateLibrary(page);
     else if(previous!==frameView){closeMediaContextMenu();notice();draw()}
     if(frameView==='v2'&&previous!==frameView)poll();
     return;
   }
   if(b.dataset.tab!==tab||seriesID||mediaVolume)navigateLibrary(b.dataset.tab);
   return
 }
 if(action==='cloud-layout'&&tab==='cloud'){toggleCloudLayout(b);return}
 if(action?.startsWith('cloud-') && tab==='cloud'){cloudAction(action.slice(6),id);return}
 switch(action){
 case 'open-source-manager':
   rpc('openSourceManager').catch(error=>notice(error.message||String(error)));
   return;
 case 'media-sidebar':
   mediaSidebarCollapsed=!mediaSidebarCollapsed;
   updateMediaSidebar();revealSelectedMediaNode();rememberPosition();return;
 case 'media-crumb':
   navigateLibrary('media',id||null,mediaVolume);
   el('mediaBreadcrumbs').querySelector('[aria-current="page"]')?.focus({preventScroll:true});
   return;
 case 'media-tree-go':
   if(seriesID===(id||null))return;
   if(id===favoritesEntryID)mediaTag='';
   navigateLibrary('media',id||null,id===favoritesEntryID?'':mediaVolume);
   focusMediaTree(action,id);return;
 case 'media-tree-branch':
   if(!expandedMediaBranches.delete(id))expandedMediaBranches.add(id);
   drawMediaTree();focusMediaTree(action,id);return;
 case 'media-layout':{
   if(tab!=='media')return;
   mediaLayout=mediaLayout==='card'?'list':'card';
   const cards=mediaLayout==='card';
   // Keep the switch in place so its thumb can animate and its focus is retained.
   updateLayoutSwitch(b,mediaLayout);
   const results=el('mediaResults');
   if(results){
     const entry=findLibraryEntry(seriesID);
     results.classList.toggle('series-list',cards);
     results.innerHTML=mediaResultMarkup(mediaPageItems(mediaRows(entry)),entry);
     observeMediaPosters(results);
   }
   window.scrollTo(0,0);rememberPosition();
   return;
 }
 case 'media-availability':{
   if(tab!=='media'||b.getAttribute('aria-pressed')==='true')return;
   if(seriesID===favoritesEntryID)favoriteAvailability=id;else mediaAvailability=id;
   mediaPage=1;selection.clear();
   const group=b.closest('.media-filter-switch');
   group.dataset.selected=id;
   group.querySelectorAll('button').forEach(option=>option.setAttribute('aria-pressed',String(option===b)));
   const listing=el('mediaListing');
   if(listing){
     listing.innerHTML=mediaListing(findLibraryEntry(seriesID));
     observeMediaPosters(listing);
   }
   window.scrollTo(0,0);rememberPosition();
   return;
 }
 case 'media-page':goToMediaPage(Number(id));return;
 case 'disk-media':mediaTag='';navigateLibrary('media',null,id);return;
 case 'show-library-volume':
   if(standaloneSources){rpc('showLibraryVolume',{id}).catch(error=>notice(error.message||String(error)));return}
   navigateLibrary('media',null,id);return;
 case 'all-disks':navigateLibrary('media');return;
 case 'set-favorite':{
   const assetID=b.dataset.assetId,selected=b.getAttribute('aria-pressed')!=='true';
   operation(async()=>{
     if(window.moraEmbedded){
       ++snapshotRequest;
       paintClassicFavorite(assetID,selected);
     }
     try{await rpc('set_favorite',{asset_uuid:assetID,selected})}
     catch(e){
       if(window.moraEmbedded)paintClassicFavorite(assetID,!selected);
       throw e;
     }
     if(!selected&&seriesID===favoritesEntryID)selection.delete(assetID);
     if(window.moraEmbedded){
       // A different tab can change the favorite again before the next check.
       lastSnapshot='';classicKey='';
       if(seriesID===favoritesEntryID)draw();
     }else await refresh();
   });
   return;
 }
case 'ai-run':runAi();return;case 'ai-retry-job':retryAiJob();return;case 'ai-review':showAiReview();return;case 'ai-add-group':addAiGroup();return;
 case 'all':{
   const rows=tab==='media'?mediaPageItems(visibleRows()).filter(a=>!a.legacy_pending):editableRows();
   const ids=rows.map(a=>a.asset_uuid||a.candidate_id),unset=ids.every(key=>selection.has(key));
   ids.forEach(key=>unset?selection.delete(key):selection.add(key));draw();return;
 }
 case 'edit':beginEdit();return;case 'scan':startScan(true);return;case 'rescan':startScan(false);return;
 case 'stop-scan':updateScan(()=>rpc('stop_scan',{id:scanJob.id}));return;
 case 'save-scan':updateScan(()=>rpc('finish_scan',{id:scanJob.id,decision:'save'}));return;
 case 'discard-scan':updateScan(()=>rpc('finish_scan',{id:scanJob.id,decision:'discard'}));return;
 case 'media-details':showMediaDetails(id);return;
 case 'play':playLibraryItem(id);return}});
el('view').addEventListener('change',e=>{
 const control=e.target;
 if(control.matches('[data-media-page]')){goToMediaPage(Number(control.value));return}
 if(control.id==='mediaPageSize'){
   const size=Number(control.value);
   if(mediaPageSizes.includes(size)&&size!==mediaPageSize){
     mediaPageSize=size;mediaPage=1;redrawMedia('#mediaPageSize');
   }
   return;
 }
 if(control.id==='mediaTagFilter'){
   mediaTag=control.value;mediaPage=1;selection.clear();redrawMedia('#mediaTagFilter');return;
 }
 const id=control.dataset.select;
 if(!id)return;
 if(control.checked)selection.add(id);else selection.delete(id);
 draw();
});
el('search').oninput=()=>{pendingPosition=null;mediaPage=1;selection.clear();redrawMedia()};el('refresh').onclick=()=>tab==='cloud'?cloudAction('refresh'):operation(async()=>{await refresh();if(tab==='sources'&&!el('aiReview').open)await readAiDraft(true)});el('group').onchange=updateForm;el('assignment').onsubmit=save;el('cancel').onclick=()=>el('organize').close();
el('organize').addEventListener('cancel',e=>{if(busy)e.preventDefault()});
el('mediaDetailsClose').ariaLabel=t('关闭','Close');el('mediaDetailsClose').onclick=()=>el('mediaDetails').close();
el('mediaDetails').addEventListener('mousedown',event=>{
 // WebKit keeps the previous selection through the next click inside it.
 if(event.button===0&&!event.ctrlKey&&!event.shiftKey&&event.target.matches('[data-media-url]')){
   window.getSelection().removeAllRanges();
 }
});
el('mediaDetails').addEventListener('click',event=>{
 const link=event.target.closest('[data-media-url]');
 if(!link)return;
 const selected=window.getSelection();
 if(event.detail&&!selected.isCollapsed&&selected.containsNode(link,true))return;
 const error=el('mediaDetailsLinkError');
 error.textContent='';
 rpc('openMediaLink',{url:link.dataset.mediaUrl}).catch(()=>{
   if(link.isConnected)error.textContent=t('无法在浏览器中打开链接。','Could not open the link in your browser.');
 });
});
el('mediaDetails').addEventListener('keydown',event=>{
 if(event.key==='Enter'&&event.target.matches('[data-media-url]')){
   event.preventDefault();
   if(!event.repeat)event.target.click();
 }
});
el('mediaDetails').addEventListener('close',event=>{
 if(event.currentTarget.open)return;
 mediaDetailsRequest++;
 el('mediaDetailsOriginal').onclick=null;
 el('mediaDetailsCoverAction').onclick=null;
 el('mediaDetailsPreview').hidden=true;
 const image=el('mediaDetailsImage');
 image.hidden=true;image.removeAttribute('src');
});
previewBlurToggle.onclick=()=>{
 blurSensitivePreviews=!blurSensitivePreviews;
 updatePreviewBlur();
 rpc('savePreviewBlur',{enabled:blurSensitivePreviews}).catch(()=>notice(t('无法保存预览模糊设置','Could not save preview protection')));
};
el('aiReviewForm').onsubmit=commitAi;el('aiRetry').onclick=retryAi;el('aiReviewCancel').onclick=closeAiReview;el('aiReviewClose').onclick=closeAiReview;
el('aiReview').addEventListener('cancel',e=>{if(aiBusy)e.preventDefault()});
el('search').placeholder=t('搜索片库或编号','Search library or ID');el('refresh').textContent=t('刷新','Refresh');el('save').textContent=t('保存','Save');el('cancel').textContent=t('取消','Cancel');
el('groupLabel').textContent=t('归入','File under');el('nameLabel').textContent=t('系列名称','Series title');el('countLabel').textContent=t('预计集数','Expected episodes');
async function poll(){if(document.hidden||busy||loading||el('organize').open)return;if(tab==='cloud'){if(!cloud.status&&!cloud.error)return cloudAction('refresh');return}if(tab==='sources'){readScan();if(!aiConfigLoaded)readAiConfig();if(!el('aiReview').open&&!aiDraftDirty&&!aiDraftSavePromise)readAiDraft(true)}loading=true;try{await refresh(true);if(pollFailure){notice('');pollFailure=false}}catch(e){if(tab!=='cloud'){pollFailure=true;notice(e.message||String(e))}}finally{loading=false}}
window.addEventListener('scroll',rememberPosition,{passive:true});
window.addEventListener('pagehide',()=>{closeMediaContextMenu();rememberPosition();if(aiDraft)saveAiDraft()});
document.addEventListener('visibilitychange',()=>{
 if(document.hidden){closeMediaContextMenu();rememberPosition()}
 else if(!loaded)poll();
 else if(tab==='sources'){readScan();if(!el('aiReview').open&&!aiDraftDirty&&!aiDraftSavePromise)readAiDraft(true)}
});
if(window.moraEmbedded){
 document.documentElement.classList.add('moraEmbedded')
 if(window.moraFrozen){
    document.documentElement.classList.add('frozen')
    el('sourceManagerButton').hidden=true
 }
 window.framePage=next=>{
   if(tab!==next)navigateLibrary(next)
   else if(tab==='media')void refresh()
   else if(!cloud.status)cloudAction('refresh')
 }
}
if(!standaloneSources&&!window.moraEmbedded&&typeof window.installFrameClient==='function'){
 try{
   frameClient=window.installFrameClient();
   frameView=tab==='cloud'?'cloud':english?'media':'v2';
 }catch{frameClient=null}
}
setMoraCoverBlur(window.moraCoverBlurRadius??9,blurSensitivePreviews);draw();poll();setInterval(poll,8000);

