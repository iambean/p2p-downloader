'use strict';
const StudioUI=(()=>{
 let ready=false, processing=false, selectedGroup='',chosen=new Set(), versions=new Map(), choices=new Map()
 const errMap={'invented-code':'原始资料没有该编号，未采用模型给出的编号。','ambiguous-code':'多处来源的作品编号不一致，请核对原文。','title-code-conflict':'标题编号与作品来源不一致，请核对后再保存。','missing-original':'缺少可验证的原文，请核对来源。','bad-translation':'请填写可用的中文译名。','filename-exists':'该文件已存在，未覆盖，请更换文件名','needs-original':'当前只有封面，深度整理需要已连接磁盘内的原片','insufficient-space':'磁盘空间不足','archive-failed':'下载成功但未收录，检查文件及盘权限后可单独重试','invalid-transfer':'请核对直链、文件扩展名及来源页面','https-required':'只接受 HTTPS 直链或本机测试地址','different-host':'下载跳转到其他主机，已停止','transfer-error':'下载未完成，请检查网络和文件权限','invalid-selection':'档案已变化或尚未选择，请重新检查','library-copy-only':'原片只读，本操作未开放','no-poster':'这条记录没有可供本机分析的缓存封面','hard-link':'硬链接超出单文件授权范围','no-video':'未发现有效视频流','invalid-media':'无法解析视频容器','unsupported-file':'暂不支持这种格式','inaccessible':'文件无权读取或尚未完成','scan-changed':'扫描范围已变化，请重新扫描','read-error':'文件读取失败','removed-delivery':'已移除此成品，可通过主动重扫重新收录','asr-unavailable':'本机语音模型未就绪，未提交任何画面或声音。可改选 L3','vision-unverified':'图像能力未验证，请勾选图像检测并重新启用','source-conflict':'内容与原始记录不同，已保留原登记','foreign-volume':'已有档案，请先只读接入，再决定是否接管写入','content-changed':'文件内容已变化，请恢复原件或移除登记后另行收录','duplicate-volume':'已有相同编号的盘，已拒绝重复接入','ai-disabled':'请先启用整理服务','consent':'授权无效或输入有变化，请重新预览','provider-failed':'服务不可用或模型检查失败，已停止调用','budget':'请调整预算','invalid-budget':'请提高本次调用次数上限','ai-busy':'请先结束上个任务','no-writable-volume':'请先连接可写的参与盘','unknown-item':'该条目暂不可用','not-found':'未找到资料','read-only':'目标盘只读，未写入','offline':'目标盘离线','outside-sandbox':'只能选择隔离片源目录','has-children':'请先处理子分类','target-changed':'文件已变化，请重新核对','invalid-folder':'未找到该目录','invalid-category':'请填写分类名称','busy':'已有扫描任务运行中','invalid-source':'来源链接无效','authorization-required':'需要明确授权','conflict':'该条目存在同步冲突','manual-conflict':'候选有独立编辑或收藏，请先保留为独立条目'}
 if(window.moraNativeSources)Object.assign(errMap,{'outside-sandbox':'请选择用户目录或已挂载的外置盘。','unauthorized':'请通过选择目录登记此范围。','volume-conflict':'检测到重复卷，已暂停读写。','wrong-marker':'磁盘标识已变化，原记录已保留。','wrong-disk':'磁盘身份不符，操作已停止。','source-not-enrolled':'请先选择并登记目标目录。'})
 Object.assign(errMap,{'invalid-drive-alias':'别名最多 32 个字，不能包含控制字符。','invalid-drive-profile':'盘号资料异常或磁盘已断开，请重新接入后核对。','profile-changed':'盘号或别名已改变，请关闭后重新打开。','confirmation-required':'新盘号需要重新确认，请关闭后重新打开。'})
 Object.assign(errMap,{'invalid-tags':'标签格式无效，请检查长度和分隔符。','tags-changed':'标签已在其他位置更改，请关闭后重新核对。','alias-conflict':'盘上别名已更改，请重新核对。'})
 const explain=e=>errMap[String(e)]||('操作未完成 · '+String(e).slice(0,64))
 const perform=async (fn)=>{try{return await fn()}catch(e){notice(explain(e));return null}}
 const button=(text,id,primary=false)=>'<button type="button" id="'+id+'"'+(primary?' class="primary"':'')+'>'+text+'</button>'
 const box=(key,title,body)=>'<dialog class="stBox" id="'+key+'"><div class="dialogHead"><h2>'+title+'</h2><button class="icon" aria-label="关闭" data-dismiss>'+icon('close')+'</button></div>'+body+'</dialog>'
 const show=id=>{if(!by(id).open)by(id).showModal()}
 const slotFor=p=>db.studio.disks.find(d=>d.volume===p?.volume)
 function canEdit(row){return !row.stub&&!row.candidate&&(db.studio.personal?!row.legacy:row.places.every(p=>slotFor(p)?.writable||(p.reference&&slotFor(p)?.state==='catalogued')))}
 const pendingStars=new Map()
 function mount(data){
  // A refresh requested before the click can arrive while a disk write is in flight.
  if(pendingStars.size)for(const row of data.items){
   const action=pendingStars.get(row.id)
   if(action)row.favorite=action.desired
  }
  if(!ready){
   setup()
   if(data.studio.personal)setupPersonal()
   if(data.workspace)setupWorkbench({button,box,show,perform,confirmAction,explain,reload})
   if(data.engine){
     SourceBrowser.mount()
     DuplicatePanel.setup({box,confirmAction,reload,explain})
   }
   ready=true
  }
  const s=data.studio
  if(data.workspace){
   const list=by('scanSlot'),value=list.value
   if(window.moraNativeSources&&s.disks.some(d=>d.code)){
     const position=d=>d.code?Number(d.code.slice(1)):d.codeState?Infinity:0
     s.disks=[...s.disks].sort((a,b)=>position(a)-position(b))
   }
   const opts=s.disks.map(d=>'<option value="'+esc(d.slot)+'">'+esc(d.label)+'</option>').join('')
   if(list.innerHTML!==opts){list.innerHTML=opts;if([...list.options].some(e=>e.value===value))list.value=value}
  }
  const active=s.disks.filter(d=>d.state==='connected').length
  by('caption').textContent='在线 '+active+' 盘　'+(s.saved.length?'可写 '+s.saved.length+' 盘':'收藏只读')
  if(data.workspace)by('caption').textContent=(window.moraNativeSources?'已连接 ':'模拟盘 ')+active+'　可播放 '+(data.external.count+data.external.local.count)
  if(s.personal)by('caption').textContent=s.disks.map(d=>d.label+' '+(d.state==='connected'?d.ready+'/'+d.total:nameMap[d.state]||'未连接')).join('　·　')
  by('caption').classList.toggle('live',s.personal?active>0:!!s.saved.length)
  by('presence').querySelector('[data-presence=in]').textContent='可播放'
  by('presence').querySelector('[data-presence=out]').textContent='仅资料'
 }
 function setupPersonal(){
  document.body.classList.add('personal')
  document.querySelector('.lab').textContent='V2 · 片库副本'
  by('sourcesPanel').innerHTML='<div class="dialogHead"><h2>片源管理</h2><button class="icon" aria-label="关闭" data-dismiss>'+icon('close')+'</button></div>'+
    '<p class="help">只读连接之前登记的原片。播放、搜索和整理均不会改动原视频或原片库。</p>'+
    '<div id="personalRows"></div><div class="stActions">'+button('刷新连接','checkSources')+'<span id="copyStatus"></span></div>'+
    '<h3>我的片库副本</h3><p class="help" id="personalCounts"></p><p class="help">收藏、分类、手工整理和进度只保存到这个 V2 副本。未连接的历史位置可以查看资料。</p>'
  by('checkSources').onclick=()=>perform(async()=>{by('checkSources').disabled=true;try{await read(true)}finally{by('checkSources').disabled=false}})
  by('personalRows').onclick=e=>{
    const button=e.target.closest('[data-drive-view]')
    if(button){by('sourcesPanel').close();selectVolume(button.dataset.driveView)}
  }
  by('editor').querySelector('.help').textContent='仅修改 V2 副本。不会写入原片库、原片所在目录或移动硬盘。'
  by('save').textContent='保存到副本'
  by('bulkRemove').hidden=by('detailsRemove').hidden=true
  by('provider').value='offline';by('provider').onchange()
  by('provider').disabled=true
  by('aiAuto').closest('label').hidden=true
  by('model').hidden=true
  by('analysisBox').querySelector('.help').textContent='当前仅允许本机规则与 Vision。只使用副本里的资料和缓存封面，不上传内容，不读取原片音轨。'
  by('aiLevel').querySelector('[value="4"]').remove()
  by('aiLevel').querySelector('[value="3"]').textContent='L3 · 本机缓存封面'
 }
 function personalRows(s){
  const view=s.disks.map(d=>'<div class="stDevice"><div class="stActions"><strong>'+esc(d.label)+'</strong><span class="stDim">'+esc(nameMap[d.state]||'无法访问')+' · 只读</span><span class="spacer"></span><button data-drive-view="'+esc(d.volume)+'">查看媒体</button></div><p>'+d.ready+' / '+d.total+' 个原片可播放</p></div>').join('')
  if(by('personalRows').innerHTML!==view)by('personalRows').innerHTML=view
  by('copyStatus').textContent='共 '+s.disks.reduce((sum,d)=>sum+d.ready,0)+' 个原片可播放'
  const c=s.counts
  by('personalCounts').textContent=(s.asOf||'2026-12-16')+' 的片库副本，包含 '+(c.media-c.legacy)+' 条正式展示记录、'+c.legacy+' 条旧库资料，另有 '+c.candidates+' 条候选待核对。'
 }
 function setup(){
  document.body.classList.add('studio')
  view.open.add('mine')
  document.querySelector('.lab').textContent='V2 隔离环境'
  by('diskButton').innerHTML=icon('drive')+'片源管理'
  by('diskButton').insertAdjacentHTML('beforebegin',button('AI 整理','aiButton'))
  by('toolbar').insertAdjacentHTML('beforeend',button('选择','chooseRows'))
  by('scroll').insertAdjacentHTML('afterbegin','<div id="startHere" hidden><div class="st-emblem">'+icon('folder')+'</div><h2>从第一个片源开始</h2><p>只扫描你指定的模拟盘或目录。可先用系统风景样片体验。</p><div class="stActions">'+button('选择片源','firstSource',true)+button('载入演示片库','firstDemo')+'</div></div>')
  by('scroll').insertAdjacentHTML('beforebegin','<div id="bulk" class="stActions" hidden><span id="selCount"></span>'+button('选择本页','pageCheck')+button('加入分类','bulkGroup')+button('AI 整理','bulkAI')+button('从片库移除','bulkRemove')+'</div>')
  document.querySelector('.navtitle').insertAdjacentHTML('afterbegin','<button class="icon" id="editGroups" aria-label="管理分类" title="管理分类">'+icon('pen')+'</button>')
  by('detailActions').insertAdjacentHTML('beforeend',button('标签','detailsTags')+button('分类','detailsGroup')+button('移除','detailsRemove'))
  by('locations').insertAdjacentHTML('afterend','<div id="extraInfo"></div>')
  by('editor').querySelector('.help').textContent='只会保存到对应的隔离片源。已确认的编辑优先于自动建议。'
  by('editWork').parentElement.insertAdjacentHTML('afterend','<div class="stActions"><label>系列<input id="editSeries" maxlength="300"></label><label>季<input id="editSeason" type="number" min="1" max="9999"></label><label>集<input id="editEpisode" type="number" min="1" max="9999"></label></div>')
  by('save').textContent='保存到片源'
  by('mediaMenu').insertAdjacentHTML('beforeend',[['tags','编辑标签…'],['group','加入分类或合集'],['ai','智能整理'],['remove','从片库移除…']].map(([a,t])=>'<button role="menuitem" data-item-action="'+a+'">'+t+'</button>').join(''))
  document.body.insertAdjacentHTML('beforeend',box('sourcesPanel','片源管理',
    '<p class="help">这里仅管理独立的模拟盘，断开与接回不影响系统挂载。外部目录和原片库均未开放。</p><div class="stActions">'+button('打开隔离目录','openRoot')+button('生成并扫描样片','demoSeed')+button('模拟下载完成','demoFetch')+'</div><div id="sourceRows"></div>'+
    '<h3>指定扫描范围</h3><div class="stActions"><select id="scanSlot" aria-label="磁盘"></select><input id="scanFolder" aria-label="相对目录" placeholder="相对目录，留空即整盘">'+button('选择目录…','picker')+'</div>'+
    '<label class="stCheck"><input id="allowArchive" type="checkbox">允许在所选盘的 .frame-meta/v2 写入资料，不修改原片</label>'+
    '<label class="stCheck"><input id="joinDisk" type="checkbox" checked>加入跨盘清单，共享盘号、别名、收藏、分类成员标题与位置提示</label>'+
    '<div class="stActions">'+button('开始扫描','scanStart',true)+button('暂停','scanPause')+button('停止','scanStop')+button('重试','scanRetry')+'</div>'+
    '<div id="taskMessage" role="status"></div><progress id="scanProgress" value="0" max="1"></progress><div id="syncStatus"></div><div id="conflictBox"></div>'+
    '<div class="stActions">'+button('重新核对参与盘','syncDrives')+button('重建本机缓存…','rebuildIndex')+'</div>'))
  document.addEventListener('click',e=>{if(e.target.closest('[data-dismiss]'))e.target.closest('dialog')?.close()})
  const sel=by('scanSlot')
  sel.innerHTML=['Local','Travel','Archive'].map((id,i)=>'<option value="'+id+'">'+['本机模拟盘','旅行盘 A','影像盘 B'][i]+'</option>').join('')
  by('openRoot').onclick=()=>perform(()=>rpc('openLab'))
  by('firstSource').onclick=sources
  by('firstDemo').onclick=()=>{sources();by('demoSeed').click()}
  by('picker').onclick=()=>perform(async()=>{
    const pick=await rpc('chooseDirectory')
    if(pick){
     if(window.moraNativeSources)await reload()
     sel.value=pick.slot;sel.dispatchEvent(new Event('change'));by('scanFolder').value=pick.scope;by('allowArchive').checked=false;sourceRows()}
  })
  by('allowArchive').onchange=sourceRows
  sel.onchange=()=>{by('allowArchive').checked=false;by('scanFolder').value='';sourceRows()}
  by('scanFolder').oninput=()=>{by('allowArchive').checked=false;sourceRows()}
  by('scanStart').onclick=()=>perform(()=>scan(sel.value,by('scanFolder').value.trim(),by('joinDisk').checked))
  by('demoSeed').onclick=()=>perform(async()=>{
    by('demoSeed').disabled=true
    try{
     await rpc('studioDemo',{authorize:true})
     for(const slot of ['Travel','Local'])if(!(await scan(slot,'样片',true)))break
    }finally{by('demoSeed').disabled=false}
  })
  by('demoFetch').onclick=()=>perform(async()=>{
    const r=await rpc('demoFetch',{authorize:true});await reload()
    notice(r.status==='registered'?'下载成品已收录':'已收录同一成品，不重复添加')
  })
  by('syncDrives').onclick=()=>perform(async()=>{apply(await rpc('syncNow'));notice('已核对清单')})
  for(const [id,action] of [['scanPause','pause'],['scanStop','cancel'],['scanRetry','retry']]){
    by(id).onclick=()=>perform(async()=>{
      const task=await rpc('scanControl',{action:by(id).dataset.action||action})
      taskStatus(task)
      if(task.state==='running')await pump()
    })
  }
  by('sourceRows').onclick=async e=>{
    const b=e.target.closest('[data-device]');if(!b)return
    const {slot,device}=b.dataset
    if(device==='driveProfile'||device==='resolveDriveCode'){
      const d=db.studio.disks.find(d=>d.slot===slot)
      if(d?.canAlias)SourceBrowser.editProfile(d,explain,device==='resolveDriveCode')
      return
    }
    if(device==='browse'){const d=db.studio.disks.find(d=>d.slot===slot);if(d?.volume){by('sourcesPanel').close();selectVolume(d.volume)}return}
    if(device==='select'&&window.moraNativeSources){SourceBrowser.go('scan');by('picker').click();return}
    if(device==='select'){if(db.engine)SourceBrowser.go('scan');sel.value=slot;sel.onchange();by('scanFolder').focus();return}
    if(device==='again'){
      if(db.engine){SourceBrowser.go('scan');sel.value=slot;sel.onchange();by('scanFolder').value=b.dataset.scope;by('allowArchive').checked=true}
      return perform(()=>scan(slot,b.dataset.scope,true))
    }
    if(device==='takeover'&&!await confirmAction('仅在另一台 Mac 已停止写入时接管，之后旧机器将只读。确认接管此盘？'))return
    if(device==='attach'&&!await confirmAction('只读加载此盘已有的 V2 档案，并将其收藏和分类清单与本机参与盘合并？不会扫描其他目录。'))return
    if(device==='join'&&!await confirmAction('参与盘可以看到盘号、别名及已收藏和已分类条目的标题与位置提示。确认加入？'))return
    await perform(async()=>{apply(await rpc('device',{slot,action:device,join:true,authorize:true,confirm:device==='takeover'}));sourceRows()})
  }
  by('conflictBox').onclick=e=>{const b=e.target.closest('[data-conflict]');if(b)perform(async()=>{
     await rpc('resolveConflict',{key:b.dataset.conflict,choice:b.dataset.choice});await reload()
  })}
  moreSetup()
 }
 function alias(volume){
    const d=db.studio?.disks.find(d=>d.volume===volume)
    if(d?.canAlias)SourceBrowser.editProfile(d,explain)
 }
 function sources(){show('sourcesPanel');sourceRows()}
 function sourceRows(){
  const s=db.studio
  if(s.personal){personalRows(s);return}
  const markup=s.disks.map(d=>{
    const btn=(op,t,extra='')=>'<button data-device="'+op+'" data-slot="'+d.slot+'" '+extra+'>'+t+'</button>'
    const active=!['offline','catalogued'].includes(d.state)
    if(window.moraNativeSources&&d.state==='catalogued')return SourceBrowser.row(d,'仅资料','',btn)
    const title=d.readOnly||d.foreign?'只读':d.writable?'可写':d.state==='new'?'未登记':nameMap[d.state]||'不可用'
    const restore=d.state==='new'?btn('attach','读取已有档案'):d.foreign&&d.state==='connected'&&!d.readOnly?btn('takeover','接管写入…'):''
    const actions=restore+(window.moraNativeSources?'':btn(active?'offline':'connect',active?'模拟断开':'接回'))+(active?btn(d.readOnly?'writable':'readonly',d.readOnly?'恢复写入':'设为只读'):'')+(active&&d.writable?btn(d.joined?'leave':'join',d.joined?'退出同步':'加入同步'):'')
    if(db.engine)return SourceBrowser.row(d,active?title:'离线',actions,btn)
    return '<div class="stDevice"><div class="stActions"><strong>'+esc(d.label)+'</strong><span class="stDim">'+(active?title:'离线')+'</span><span class="spacer"></span>'+actions+'</div><div class="stActions">'+d.scopes.map(scope=>btn('again','重扫 '+esc(scope||'整盘'),'data-scope="'+esc(scope)+'" '+(d.writable?'':'disabled'))).join('')+(active&&!d.readOnly?btn('select','选择范围'):'')+'</div></div>'
  }).join('')
  if(by('sourceRows').dataset.last!==markup){
   const expanded=new Set([...by('sourceRows').querySelectorAll('details[open]')].map(d=>d.dataset.key))
   by('sourceRows').innerHTML=markup;by('sourceRows').dataset.last=markup
   for(const d of by('sourceRows').querySelectorAll('details'))d.open=expanded.has(d.dataset.key)
  }
  const target=s.disks.find(d=>d.slot===by('scanSlot').value)
  if(!target){by('scanStart').disabled=true;return}
  by('scanStart').disabled=(window.moraNativeSources&&!target.attachedSource)||processing||!by('allowArchive').checked||target.readOnly||target.foreign||['conflict','offline'].includes(target.state)
  by('joinDisk').disabled=!!target.volume
  if(target.volume)by('joinDisk').checked=target.joined
  else if(db.engine&&by('joinDisk').dataset.lastSlot!==target.slot)by('joinDisk').checked=false
  by('joinDisk').dataset.lastSlot=target.slot
  const names=arr=>arr.map(k=>s.disks.find(d=>d.slot===k).label).join('、')||'无'
  by('syncStatus').textContent='清单已核对 '+names(s.saved)+'　未同步 '+names(s.pending)
  by('conflictBox').innerHTML=s.conflicts.map(c=>'<h3>清单修改冲突，请选择要保留的版本</h3>'+c.choices.map(x=>'<button data-conflict="'+esc(c.key)+'" data-choice="'+esc(x.id)+'">'+esc(x.value?.name||'取消或移除')+'</button>').join('')).join('')
  if(!processing)taskStatus(s.job)
 }
 function taskStatus(task){
  const running=task?.state==='running',paused=task?.state==='paused'
  by('scanPause').disabled=!running&&!paused;by('scanPause').textContent=paused?'继续':'暂停';by('scanPause').dataset.action=paused?'resume':'pause'
  by('scanStop').disabled=!paused&&!running
  by('scanRetry').disabled=!task||!['partial','cancelled'].includes(task.state)
  by('scanProgress').hidden=!task
  if(!task){by('taskMessage').textContent='选择范围后，可在这里查看扫描结果。';SourceBrowser.update(null);return}
  by('scanProgress').max=Math.max(1,task.total);by('scanProgress').value=task.done
  const title={running:'扫描中',complete:'已完成',paused:'已暂停',cancelled:'已停止',partial:'部分未完成'}[task.state]
  by('taskMessage').textContent=title+'　'+task.done+'/'+task.total+'　新增 '+task.added+'　未变化 '+task.unchanged+'　重定位 '+task.moved+'　未处理 '+(task.total-task.done)+'　失败 '+task.failed.length+'　跳过 '+(task.skipped?.length||0)+[...task.failed,...(task.skipped||[])].map(x=>'\n'+x.relative+'　'+explain(x.reason)).join('')
  SourceBrowser.update(task,running,paused)
 }
 async function reload(){apply(await rpc('snapshot'))}
 async function scan(slot,scope,join){
  const job=await rpc('scan',{slot,scope,authorize:true,join});taskStatus(job)
  return pump()
 }
 async function pump(){
  if(processing)return false
  processing=true
  let result
  try{
    do{result=await rpc('step');taskStatus(result);await new Promise(r=>setTimeout(r,45))}while(result.state==='running')
  }finally{processing=false;await reload()}
  return result?.state==='complete'
 }

 function categories(){
  for(const g of db.studio.groups)group('mine:'+g.id,g.name,g.parent?'mine:'+g.parent:'mine')
  for(const row of db.items)if(row.membership){
   for(const key of Object.keys(row.membership))buckets.get('mine:'+key)?.ids.add(row.id)
  }
  for(const [k,t] of [['titles','片名和标签'],['related','副本与版本'],['episodes','系列与集号']])group('review-'+k,t,'issues')
  for(const r of db.items){
    if(r.stub||r.legacy)continue
    const a=r.analysis, pending=a?.state==='review'
    const addIssue=key=>{group('inbox').ids.add(r.id);group('review-'+key).ids.add(r.id)}
    if(pending||(/^\d+$/u.test(r.name)&&!a&&!r.manual))addIssue('titles')
    if(r.related?.length||r.places.some(p=>p.status==='conflict'))addIssue('related')
    if(pending&&(a.proposal.series||a.proposal.episode))addIssue('episodes')
  }
  if(db.studio.personal||db.workspace){
    group('past','历史候选')
    group('oldItems','旧库待迁移')
    group('availableNow','当前可播放')
    for(const r of db.items){
      if(r.legacy)group('oldItems').ids.add(r.id)
      if(r.places.some(p=>p.status==='available'))group('availableNow').ids.add(r.id)
    }
    return
  }
  const drive=group('cloud','Google Drive')
  for(const f of db.studio.cloud||[]){
    items.set(f.id,{...f,cloud:true,cover:f.has_thumbnail,places:[{volume:'drive',status:'metadata'}],tags:[],sources:[],search:f.name.toLowerCase()})
    drive.ids.add(f.id)
  }
 }
 function nav(branch){
   const entries=['titles','related','episodes'].map(k=>group('review-'+k))
   const links=(db.studio.personal||db.workspace)?['availableNow','oldItems','past'].map(k=>branch(k,group(k).title,group(k).ids.size,'',icon(k==='availableNow'?'drive':'folder'),false)).join(''):branch('cloud','Google Drive','', '',icon('folder'),false)
   return (view.open.has('inbox')?entries.map(g=>branch(g.key,g.title,g.ids.size,'nested','',false)).join(''):'')+links
 }
 function rowID(id){return db.items.find(r=>r.places.some(p=>p.id===id))?.id||id}
 function chosenPlace(row,list){
  const id=versions.get(row?.id)
  return id&&list.find(p=>p.id===id)
 }
 function detailPlace(row){
  const locations=row.places.filter(p=>inLocation(p,row))
  return chosenPlace(row,locations)||place(row,locations)||firstPlace(row)
 }
 function place(row,list=row?.places.filter(p=>inLocation(p,row))||[]){
  if(row?.stub||row?.cloud||row?.candidate||row?.legacy)return null
  const pick=chosenPlace(row,list)
  if(pick)return pick.status==='available'?pick:null
  if(new Set(list.map(p=>p.version)).size>1){
    const playable=list.filter(p=>p.status==='available')
    return playable.find(p=>p.preferred)||(new Set(playable.map(p=>p.version)).size===1?playable[0]:null)
  }
  return list.find(p=>p.status==='available')
 }
 function afterRender(){
  const s=db.studio,zero=db.items.length===0&&view.scope!=='cloud'
  by('startHere').hidden=!zero
  if(!s.saved.length)for(const star of by('results').querySelectorAll('.star')){
     star.disabled=true;star.title='没有可写参与盘'
  }
  if(by('sourcesPanel').open)sourceRows()
  by('detailStar').disabled=!s.saved.length
  document.querySelectorAll('.card[data-item]').forEach(card=>{
    const r=items.get(card.dataset.item)
    if(r?.cloud||r?.stub||r?.candidate)return
    const select=document.createElement('input')
    select.type='checkbox';select.className='stPick';select.setAttribute('aria-label','选择 '+r.name)
    select.checked=chosen.has(r.id)
    select.onchange=()=>{if(select.checked)chosen.add(r.id);else chosen.delete(r.id);selection()}
    card.append(select)
  })
  selection()
  if(view.scope==='cloud')by('count').textContent=matches.length+' 项 · 演示数据'
  if(by('analysisBox')?.open)aiStatus()
  if(s.analysis?.state==='running'&&!aiLoop)runAI()
  if(view.scope==='inbox'&&matches.length===0&&db.items.length)setTimeout(()=>{
    if(view.scope==='inbox'&&!matches.length)by('empty').innerHTML='<h3>没有待核对的内容</h3><p>新建议和需要确认的文件会显示在这里。</p>'
  },0)
  by('chooseRows').disabled=view.scope==='cloud'
  if(view.scope==='cloud'){by('tag').disabled=true;by('presence').hidden=true}
  else by('presence').hidden=false
 }
 function selection(){
  for(const id of chosen)if(!items.has(id))chosen.delete(id)
  by('selCount').textContent='已选 '+chosen.size
  by('bulkRemove').disabled=by('bulkAI').disabled=!chosen.size
  by('bulkGroup').disabled=!chosen.size||!db.studio.saved.length
 }
 function details(r){
  by('detailsTags').hidden=!r.tagToken
  if(r.candidate){by('extraInfo').replaceChildren();return}
  by('edit').disabled=!canEdit(r)
  by('detailsRemove').disabled=r.stub||!r.places.some(p=>slotFor(p)?.writable)
  by('detailsGroup').disabled=!db.studio.saved.length
  by('detailStar').disabled=!db.studio.saved.length
  let html=''
  if(!r.stub&&!db.studio.personal&&r.places.length>1){
   const options=r.places.map(p=>{
    const included=inLocation(p,r)
    const state=!included?' disabled':p.id===versions.get(r.id)?' selected':''
    const label=[included?'':'不符合筛选',p.preferred?'优先':'',p.edition,drives.get(p.volume).title,p.relative.split('/').pop()]
    return '<option value="'+esc(p.id)+'"'+state+'>'+esc(label.filter(Boolean).join(' / '))+'</option>'
   })
   const auto=r.places.some(p=>p.preferred&&inLocation(p,r))?'自动选择优先版本':'自动选择同一版本'
   html+='<div class="stActions"><label>播放位置 <select id="useLocation"><option value="">'+auto+'</option>'+options.join('')+'</select></label></div>'
  }
  if(r.stub)html+='<p class="help">精简清单中的离线条目，接入原片盘后可核对。</p>'
  else if(db.studio.personal)html+='<p class="help">'+(r.legacy?'历史资料仅供查阅，原片未接入。':'整理结果仅保存在 V2 片库副本。')+'</p>'
  else if(!canEdit(r))html+='<p class="help">编辑原片资料需接回并允许写入该条目的各个登记位置。</p>'
  if(db.workspace&&r.places.some(p=>p.reference))html+='<p class="help">保留了原位置资料。请先在片源管理中接入对应目录。</p>'
  if(!r.stub)for(const p of r.places){
    if(!db.studio.personal&&(p.status==='missing'||p.status==='offline'||p.reference))html+='<button data-locate="'+esc(p.id)+'">重新定位 '+esc(p.relative.split('/').pop())+'…</button>'
    if(p.status==='conflict')html+='<p class="help">文件信息不符，已暂停该位置的播放。请核对磁盘及文件后重扫。</p>'
    if(p.status==='denied')html+='<p class="help">没有读取权限，请恢复权限后刷新。</p>'
    if(p.previous?.length)html+='<p class="help">原路径　'+p.previous.map(esc).join(' → ')+'</p>'
    if(r.places.length>1&&p.technical)html+='<p class="help">'+esc([drives.get(p.volume)?.title,p.edition,p.technical.container,p.technical.width+' × '+p.technical.height,time(p.technical.duration_seconds)].filter(Boolean).join(' · '))+'</p>'
  }
  if(!r.stub&&!r.legacy)html+=button('智能整理','detailsAI')
  if(r.manual)html+=' <span class="stDim">已保留手工修改</span>'
  for(const c of r.related||[]){
    if(c.item===r.id||!items.has(c.item))continue
    const edition=c.kind==='edition',name=esc(items.get(c.item)?.name||'已知视频')
    html+='<div class="stReview">'+(edition?'与「'+name+'」可能是不同版本。'+esc(c.reason||'文件内容不同'):'文件内容与「'+name+'」一致，保留原片。')+'<div class="stActions"><button data-merge="'+esc(c.item)+'" data-version="'+esc(c.version)+'" data-edition="'+edition+'">'+(edition?'确认为另一版本':'确认关联位置')+'</button><button data-separate>保持独立</button></div></div>'
  }
  if(r.analysis)html+=suggestion(r)
  by('extraInfo').innerHTML=html
  if(by('useLocation'))by('useLocation').onchange=e=>{
    if(e.target.value)versions.set(r.id,e.target.value);else versions.delete(r.id)
    paintPlayer(r);by('facts').innerHTML=facts(r)
  }
  by('extraInfo').onclick=e=>{
    const b=e.target.closest('button');if(!b)return
    if(b.id==='detailsAI')openAI([r.id])
    if(b.dataset.locate)perform(async()=>{
      const pick=await rpc('chooseFile');if(!pick)return
      const disk=db.studio.disks.find(d=>d.slot===pick.slot)
      if(!disk?.writable){notice('请先在片源管理中登记可写的目标盘');return}
      if(!await confirmAction('只核对 '+disk.label+' 中的 '+pick.scope+'。内容完全一致时，同盘更新位置，跨盘生成待确认关联。'))return
      const result=await rpc('locateFile',{id:r.id,location:b.dataset.locate,slot:pick.slot,relative:pick.scope,authorize:true})
      await reload();showDetails(result.id)
    })
    if(b.hasAttribute('data-separate'))perform(async()=>{await rpc('resolveVersion',{id:r.id});await reload()})
    if(b.dataset.merge)perform(async()=>{
      if(db.engine&&!await confirmAction(b.dataset.edition==='true'?'把这个文件作为另一个视频版本保留，继续吗？':'确认关联这两个位置？旧位置及收藏会保留，原文件保持原位。'))return
      const result=await rpc('link',{id:r.id,source:b.dataset.merge,version:b.dataset.version,edition:b.dataset.edition==='true'})
      by('detail').close();await reload()
      notice(b.dataset.edition==='true'?'已归入同一条目，两个版本分别记录进度':'已关联两处位置，未改动原片')
    })
    if(b.dataset.review==='correct')window.correctSuggestion(r)
    else if(b.dataset.review)review(r.id,b.dataset.review)
  }
 }
 function menu(b,k,r){
  if(r.cloud||r.candidate){b.hidden=k!=='details';return}
  if(k==='tags')b.hidden=!r.tagToken
  if(k==='group')b.hidden=!db.studio.saved.length
  if(['remove','ai'].includes(k))b.hidden=!!r.stub||!!r.legacy||!!(db.studio.personal&&k==='remove')
 }
 function action(k,row){
  if(k==='tags')editItemTags(row,explain)
  else if(k==='remove')remove([row.id])
  else if(k==='group')groups([row.id])
  else if(k==='ai')openAI([row.id])
  else return false
  return true
 }
 function paintStar(id,value){
  const row=items.get(id)
  if(!row)return
  row.favorite=value
  const stars=group('stars').ids
  if(value)stars.add(id);else stars.delete(id)
  const counter=by('tree').querySelector('[data-go="stars"] .num')
  if(counter)counter.textContent=stars.size
  delete by('tree').dataset.last
  const button=by('results').querySelector('[data-star="'+CSS.escape(id)+'"]')
  if(button){
   button.setAttribute('aria-pressed',String(value))
   button.setAttribute('aria-label',value?'取消收藏':'收藏')
  }
  if(selected===id)toggleStarLabel(row)
  if(db.studio.recovery)db.studio.recovery.favorites=stars.size
 }
 window.frameFavoriteChanged=(id,value)=>{
  if(!db?.studio||!items.has(id)||items.get(id).stub){void read(true);return}
  if(!pendingStars.has(id)){
   paintStar(id,value)
   if(view.scope==='stars')render(false,selectedAnchor())
  }
 }
 async function star(id){
  const row=items.get(id)
  if(!row||row.candidate||row.cloud||!db.studio.saved.length)return
  const pending=pendingStars.get(id)
  if(pending){
   pending.desired=!pending.desired
   paintStar(id,pending.desired)
   return
  }
  const state={confirmed:!!row.favorite,desired:!row.favorite}
  pendingStars.set(id,state)
  paintStar(id,state.desired)
  let res
  try{
   while(state.confirmed!==state.desired){
    const value=state.desired
    res=await rpc('favorite',{id,selected:value,incremental:!row.stub})
    state.confirmed=value
    if(res.session===db.session&&res.revision>db.revision)db.revision=res.revision
   }
   if(res.pending?.length)notice('已保存，其他参与盘接回后同步')
  }catch(e){
   paintStar(id,state.confirmed)
   notice(explain(e))
   void read(true)
  }finally{pendingStars.delete(id)}
  if(row.stub||res?.id!==id||res?.session!==db.session){
   if(res)await perform(reload)
  }else if(view.scope==='stars')render(false,selectedAnchor())
 }
 function groups(ids=[]){
  const s=db.studio
  const gs=s.groups
  by('groupsBody').innerHTML='<p class="help">'+(ids.length?'对 '+ids.length+' 条媒体调整归属。':'创建层级分类或有播放顺序的合集。')+(db.studio.personal?' 仅保存到本机 V2 副本。':' 仅向参与盘同步必要标题与归属。')+'</p>'+
   gs.map(g=>{
    const member=ids.length&&ids.every(i=>items.get(i)?.membership?.[g.id]!==undefined)
    return '<div class="stActions stDevice" data-g="'+esc(g.id)+'"><span class="stDim">'+(g.type==='category'?'分类':'合集')+'</span><input aria-label="名称" value="'+esc(g.name)+'">'+(ids.length?'<button data-method="member" data-state="'+(!member)+'">'+(member?'移出':'加入')+'</button>':'')+'<button data-method="rename">改名</button><button data-method="delete">删除分类</button></div>'
   }).join('')+
   '<div class="stActions"><select id="gType"><option value="category">分类</option><option value="collection">合集</option></select><input id="gTitle" placeholder="新名称"><select id="gParent"><option value="">顶层</option>'+gs.filter(g=>g.type==='category').map(g=>'<option value="'+esc(g.id)+'">'+esc(g.name)+'</option>').join('')+'</select>'+button('创建','gSave',true)+'</div><div id="gOrder"></div>'
  for(const g of gs.filter(g=>g.type==='collection')){
   const members=db.items.filter(x=>x.membership?.[g.id]!==undefined).sort((x,y)=>x.membership[g.id]-y.membership[g.id])
   if(!members.length)continue
   by('gOrder').insertAdjacentHTML('beforeend','<h3>'+esc(g.name)+' · 排序</h3>'+members.map((x,i)=>'<div class="stActions"><span class="spacer">'+esc(x.name)+'</span><input type="number" min="0" aria-label="播放次序" value="'+x.membership[g.id]+'"><button data-method="order" data-item-id="'+esc(x.id)+'" data-collection="'+g.id+'">更新顺序</button></div>').join(''))
  }
  by('groupsBody').onclick=e=>{
    const b=e.target.closest('button');if(!b)return
    const row=b.closest('[data-g]')
    perform(async()=>{
       if(b.id==='gSave')await rpc('category',{action:'new',type:by('gType').value,parent:by('gParent').value,name:by('gTitle').value})
       else if(b.dataset.method==='member'){
         let order=Math.max(0,...db.items.map(r=>r.membership?.[row.dataset.g]||0))
         for(let i=0;i<ids.length;i+=250)
           await rpc('membership',{group:row.dataset.g,ids:ids.slice(i,i+250),selected:b.dataset.state==='true',order:order+i+1})
       }else if(b.dataset.method==='order')await rpc('membership',{group:b.dataset.collection,id:b.dataset.itemId,selected:true,order:Number(b.previousElementSibling.value)})
       else if(b.dataset.method==='delete'){
         if(!await confirmAction('移除分类与成员关系，原片和其他分类会保留。'))return
         await rpc('category',{action:'delete',id:row.dataset.g})
       }else await rpc('category',{action:'rename',id:row.dataset.g,name:row.querySelector('input').value})
       await reload();groups(ids)
    })
  }
  for(const b of by('groupsBody').querySelectorAll('button'))b.disabled=!s.saved.length
  show('groupsBox')
 }
 function confirmAction(text){
   by('askText').textContent=text
   by('ask').returnValue=''
   show('ask')
   return new Promise(done=>by('ask').onclose=()=>done(by('ask').returnValue==='yes'))
 }
 function remove(ids){
   const rows=ids.map(id=>items.get(id)).filter(r=>r&&!r.stub)
   const html=rows.map(r=>'<div class="stDevice" data-del="'+r.id+'"><strong>'+esc(r.name)+'</strong>'+
    r.places.map(p=>'<label class="stCheck"><input type="radio" name="'+r.id+'" value="'+esc(p.id)+'" '+(r.places.length===1||view.disk===p.volume?'checked':'')+'>'+esc(drives.get(p.volume).title)+'　'+esc(p.relative)+(slotFor(p)?.writable?'':' · 离线或只读')+'</label>').join('')+
    (r.places.length>1?'<label class="stCheck"><input type="radio" name="'+r.id+'" value="*">移除全部登记位置</label>':'')+'</div>').join('')
   by('removeBody').innerHTML=html
   by('removeResult').textContent=''
   by('confirmRemove').disabled=false
   by('confirmRemove').onclick=()=>perform(async()=>{
     const entries=[]
     for(const row of by('removeBody').children){
       const selected=row.querySelector('input:checked')
       if(!selected){notice('请逐项选择位置');return}
       entries.push({id:row.dataset.del,location:selected.value,all:selected.value==='*'})
     }
     if(!entries.length)return
     by('confirmRemove').disabled=true
     const labels=Object.fromEntries(rows.flatMap(r=>r.places.map(p=>[p.id,drives.get(p.volume)?.title+' / '+p.relative])))
     let res
     try{res=await rpc('remove',{entries,confirm:true})}catch(e){by('confirmRemove').disabled=false;throw e}
     for(const e of entries)chosen.delete(e.id)
     by('confirmRemove').disabled=true
     if(by('detail').open)by('detail').close()
     await reload()
     by('removeResult').textContent='已移除 '+res.removed+' 处，未完成 '+res.failed.length+' 处。原片均已保留。'+res.failed.map(x=>'\n'+labels[x.location]+'　'+explain(x.reason)).join('')
     by('removeBody').innerHTML=''
     if(res.locations.length){
       const result=document.createElement('details')
       result.innerHTML='<summary>已移除登记的位置</summary>'+res.locations.map(id=>'<p>'+esc(labels[id])+'</p>').join('')
       by('removeBody').append(result)
     }
     if(res.failed.length){
      by('removeBody').insertAdjacentHTML('beforeend',button('重试未完成项','retryRemoval'))
      by('retryRemoval').onclick=()=>remove([...new Set(res.failed.map(r=>r.id))])
     }
   })
   show('removeBox')
 }

 function moreSetup(){
  document.body.insertAdjacentHTML('beforeend',box('groupsBox','我的分类与合集','<div id="groupsBody"></div>')+
   box('removeBox','从片库移除','<p class="help">只清理登记资料，保留视频原文件。最后一处移除时将清除收藏、分类和手工修改。可主动重扫为新条目。</p><div id="removeBody"></div><p id="removeResult" role="status"></p><div class="stActions">'+button('确认移除登记','confirmRemove',true)+'</div>')+
   box('ask','确认操作','<p id="askText"></p><div class="stActions">'+button('取消','askNo')+button('确认','askYes',true)+'</div>'))
  by('askNo').onclick=()=>by('ask').close()
  by('askYes').onclick=()=>by('ask').close('yes')
  by('rebuildIndex').onclick=()=>perform(async()=>{
    if(await confirmAction('仅清空本机索引与进度，随后从当前接入盘重建。离线盘的完整资料需等它接回。')){
      cache.clear();apply(await rpc('clearCache',{confirm:true}));notice('本机缓存已重建')
    }
  })
  by('editGroups').onclick=()=>groups()
  by('detailsTags').onclick=()=>editItemTags(items.get(selected),explain)
  by('detailsGroup').onclick=()=>groups([selected])
  by('detailsRemove').onclick=()=>remove([selected])
  by('chooseRows').onclick=()=>{
    const on=document.body.classList.toggle('selectMode')
    by('bulk').hidden=!on;by('chooseRows').textContent=on?'完成':'选择'
    if(!on){chosen.clear();document.querySelectorAll('.stPick').forEach(el=>el.checked=false)}
    selection()
  }
  by('pageCheck').onclick=()=>{
    const list=[...document.querySelectorAll('.stPick')],all=list.every(e=>e.checked)
    list.forEach(e=>{e.checked=!all;e.onchange()});selection()
  }
  by('bulkGroup').onclick=()=>groups([...chosen])
  by('bulkRemove').onclick=()=>remove([...chosen])
  by('bulkAI').onclick=()=>openAI([...chosen])
  by('aiButton').onclick=()=>openAI(matches.filter(r=>!r.stub&&!r.cloud).map(r=>r.id))
  if(typeof setupAI==='function')setupAI()
 }

 function cloudCard(row){
   const info=[row.kind==='image'?'图片':row.kind==='audio'?'音频':'视频',row.name.split('.').pop().toUpperCase(),size(row.bytes)].filter(Boolean).join(' · ')
   return '<article class="card cloudPresentation" data-item="'+esc(row.id)+'">'+thumb(row,false)+'<div class="info"><h3 title="'+esc(row.name)+'">'+esc(row.name)+'</h3><small>'+esc(info)+'</small></div><div class="meta">'+dot('cloud')+'<span class="state">Google Drive</span></div><button class="hit" data-detail="'+esc(row.id)+'" aria-label="预览 '+esc(row.name)+'"></button></article>'
 }
 function openCloud(row){
    by('cloudImage').src=cache.get(row.id)||''
    by('cloudName').textContent=row.name
    show('cloudPreview')
 }
 let batch=[],preview=null,aiLoop=false,settingsEdited=false,previewGeneration=0
 function aiStatus(){
   const a=db.studio.ai,t=db.studio.analysis
   const remaining=a.remaining?.ids?.filter(id=>items.has(id))||[]
   by('resumePending').hidden=by('discardPending').hidden=!remaining.length
   by('resumePending').disabled=!a.enabled||settingsEdited
   by('resumePending').textContent='重新预览未完成的 '+remaining.length+' 条'
   by('aiActive').textContent=a.enabled?'当前会话 · '+a.provider+' / '+a.model+(a.auto?' · 自动整理':' · 手动整理'):'尚未启用'
   for (const option of by('aiLevel').options)if(+option.value>2)option.disabled=!a.vision
   if(!a.vision&&+by('aiLevel').value>2)by('aiLevel').value='2'
   if(settingsEdited&&a.enabled)by('aiActive').textContent+='　设置已修改，须重新验证才能使用新配置。'
   by('aiPreview').disabled=!a.enabled||!batch.length||settingsEdited||by('enableAI').disabled
   by('aiMessage').textContent=t?({running:'运行中',complete:'完成',partial:'部分失败',paused:'已暂停',limit:'已到单任务上限',budget:'预算用尽',cancelled:'已取消'}[t.state]+'　批次 '+t.batch+'　'+t.done+' / '+t.total+'　待核对 '+t.review+'　已应用 '+t.applied+'　失败 '+t.failed.length+'\n'+t.failed.map(f=>explain(f.reason)).slice(0,3).join(' ')):'暂无任务'
   const controls={pause:'running',resume:'paused',retry:'partial',extend:'budget',continue:'limit'}
   for(const b of by('aiButtons').children)b.hidden=b.dataset.ctrl==='cancel'?!['running','paused','limit','budget'].includes(t?.state):controls[b.dataset.ctrl]!==t?.state
   if(!aiLoop&&t?.state==='running')runAI()
 }
 function setupAI(){
    document.body.insertAdjacentHTML('beforeend',box('cloudPreview','Google Drive · 展示验证',
     '<img id="cloudImage" alt="样片封面"><h3 id="cloudName"></h3><p class="help">这是一份隔离的云盘目录样例。没有连接真实账户。</p>')+box('analysisBox','AI 整理',
      '<p class="help">默认关闭。基础入库不等待 AI。本机规则与 Vision 可离线使用。其他服务须经配置和能力检查，可能联网或计费。</p>'+
      '<div id="aiActive"></div><div class="stActions"><select id="provider" aria-label="服务"><option value="codex">Codex CLI</option><option value="offline">本机规则 + Vision</option><option value="deepseek">DeepSeek</option><option value="kimi">Kimi</option><option value="bailian">阿里云百炼</option><option value="local">本地模型</option><option value="custom">自定义接口</option></select>'+
      '<input id="model" aria-label="模型" value="codex" placeholder="模型 ID"></div>'+
      '<input id="endpoint" hidden aria-label="兼容接口" placeholder="兼容接口根地址，含版本路径">'+
      '<div class="stActions" id="aiRemote"><input id="sessionKey" type="password" autocomplete="off" placeholder="独立会话 Key，不读取本机账号"><label>调用预算 <input id="budget" type="number" min="0" max="10000" value="10"> 次</label><label><input id="checkImages" type="checkbox"> 验证图像能力</label></div>'+
      '<p class="help" id="aiLimit">启用时单独发送一次测试文本，勾选图像另发一张纯色测试图。测试请求也可能计费。资料分析按请求次数限额，不自动切换服务。密钥仅在本次进程内使用。</p>'+
      '<label class="stCheck"><input type="checkbox" id="aiAuto">扫描或下载后自动分析 L1、L2，发送必要的文件名、目录名、标题、来源和候选信息</label>'+
      '<div class="stActions">'+button('验证并启用','enableAI',true)+button('关闭并撤销授权','disableAI')+button('重新预览未完成项','resumePending')+button('放弃未完成项','discardPending')+'</div>'+
      '<h3 id="batchTitle"></h3><div class="stActions"><select id="aiLevel"><option value="1">L1 · 基础文字</option><option value="2" selected>L2 · 文字与候选</option><option value="3">L3 · 代表帧</option><option value="4">L4 · 多帧、字幕与转录</option></select>'+button('预览输入','aiPreview')+'</div>'+
      '<div id="aiEvidence"></div>'+button('确认本批输入并开始','aiStart',true)+
      '<p id="aiMessage"></p><div class="stActions" id="aiButtons">'+Object.entries({pause:'暂停',resume:'继续',cancel:'取消任务',retry:'重试失败项',extend:'按新预算继续',continue:'继续下一批'}).map(([k,v])=>'<button data-ctrl="'+k+'">'+v+'</button>').join('')+'</div>'))
    by('provider').onchange=()=>{
      const val=by('provider').value
      by('sessionKey').value=''
      by('endpoint').hidden=['codex','offline','mlx'].includes(val)
      by('aiRemote').hidden=by('aiLimit').hidden=['offline','mlx'].includes(val)
      by('checkImages').checked=false
      by('model').value=val==='mlx'?'Qwen3-4B':['codex','offline'].includes(val)?val:''
      by('model').disabled=['offline','mlx'].includes(val)
      by('endpoint').value=({deepseek:'https://api.deepseek.com/v1',kimi:'https://api.moonshot.cn/v1',bailian:'https://dashscope.aliyuncs.com/compatible-mode/v1',local:'http://127.0.0.1:11434/v1'})[val]||''
      edited()
    }
    function edited(){
      clearPreview()
      settingsEdited=true
      if(db?.studio&&by('analysisBox').open)aiStatus()
    }
    function clearPreview(){
      previewGeneration++
      preview=null;by('aiStart').hidden=true;by('aiEvidence').innerHTML=''
    }
    for(const key of ['model','endpoint','sessionKey','aiAuto','checkImages'])by(key).oninput=edited
    by('aiLevel').oninput=clearPreview
    by('analysisBox').onclose=()=>{by('sessionKey').value='';clearPreview()}
    by('enableAI').onclick=()=>perform(async()=>{
      const provider=by('provider').value,model=by('model').value.trim(),endpoint=by('endpoint').value.trim(),budget=Number(by('budget').value)
      if(!model){notice('请填写模型 ID');return}
      if(!['offline','mlx'].includes(provider)&&!await confirmAction('将向 '+provider+' / '+model+' 发送一次测试文本'+(by('checkImages').checked?'和一次纯色图测试':'')+'，可能产生费用。启用后允许处理 L1、L2。'+(by('aiAuto').checked?'后续下载和扫描会自动调用该服务。':'仅主动发起分析时使用。')))return
      clearPreview()
      const generation=previewGeneration
      by('aiPreview').disabled=true;by('enableAI').disabled=true;by('aiActive').textContent='正在验证模型能力…'
      try{
       await rpc('aiSetup',{provider,model,endpoint,budget,enabled:true,confirmed:true,vision:by('checkImages').checked,auto:by('aiAuto').checked,sessionKey:by('sessionKey').value})
       if(generation===previewGeneration)settingsEdited=false
      }finally{by('sessionKey').value='';by('enableAI').disabled=false;await reload()}
    })
    by('disableAI').onclick=()=>perform(async()=>{by('sessionKey').value='';clearPreview();await rpc('aiSetup',{enabled:false});await reload()})
    by('resumePending').onclick=()=>{
       const a=db.studio.ai
       if(!a.enabled||!a.remaining)return
       openAI(a.remaining.ids)
       by('aiLevel').value=String(a.remaining.level>2&&!a.vision?2:a.remaining.level)
       by('aiPreview').click()
    }
    by('discardPending').onclick=()=>perform(async()=>{await rpc('aiDiscard');await reload()})
    by('aiPreview').onclick=()=>perform(async()=>{
      clearPreview()
      if(settingsEdited)return
      const level=Number(by('aiLevel').value),generation=previewGeneration
      if(level>=3&&!await confirmAction(db.studio.personal?'预览本批的缓存封面并在本机识别？不会外发或读取原视频。':'本机将提取本批的'+(level===3?'一张代表帧':'三个时间点画面、前 90 秒内置字幕和本机语音转录（不发送音频）')+'。预览不会发送给外部服务。'))return
      const ids=level>2?batch.slice(0,10):batch.slice(0,1000)
      by('aiEvidence').textContent=level===4?'正在本机提取画面、字幕和语音转录…':'正在准备本批输入…'
      let data
      try{data=await rpc('aiPreview',{ids:ids.slice(0,10),level})}
      catch(e){clearPreview();throw e}
      if(!by('analysisBox').open||generation!==previewGeneration||Number(by('aiLevel').value)!==level)return
      preview={ids,level,grant:data.grant}
      by('aiEvidence').innerHTML='<p>'+esc(db.studio.ai.provider)+' / '+esc(db.studio.ai.model)+' · '+ids.length+' 条 · L'+level+(ids.length>10?'，展示首批 10 条':'')+(batch.length>ids.length?'，余下需另选批次':'')+'</p>'+
       data.items.map(d=>{
        const {images,...text}=d
        return '<details><summary>'+esc(d.name)+'</summary><pre>'+esc(JSON.stringify(text,null,2))+'</pre>'+(images||[]).map(b=>'<img alt="本机预览" src="data:image/jpeg;base64,'+b+'">').join('')+'</details>'
       }).join('')
      by('aiStart').hidden=false
    })
    by('aiStart').onclick=()=>perform(async()=>{
      if(!preview||settingsEdited)return
      const selectedBatch=preview
      clearPreview()
      await rpc('aiStart',selectedBatch);await reload()
    })
    by('aiButtons').onclick=e=>perform(async()=>{
      const action=e.target.closest('button')?.dataset.ctrl
      if(!action)return
      if(action==='retry'&&db.studio.analysis.level>2){
        const t=db.studio.analysis
        openAI(t.failed.map(x=>x.id));by('aiLevel').value=String(t.level);by('aiPreview').click()
        return
      }
      if(action==='extend'&&!await confirmAction('将本次会话调用上限增加至 '+by('budget').value+' 次？'))return
      await rpc('aiControl',{action,budget:Number(by('budget').value),confirmed:true})
      await reload()
    })
 }
 function openAI(ids){
   batch=ids.filter(id=>items.has(id)&&!items.get(id).stub&&!items.get(id).cloud&&!items.get(id).legacy&&!items.get(id).candidate)
   by('batchTitle').textContent='选中 '+batch.length+' 条 · 预览后开始'
   by('aiEvidence').innerHTML='';by('aiStart').hidden=true;preview=null
   show('analysisBox');aiStatus()
 }
 async function runAI(){
    if(aiLoop)return
    aiLoop=true
    try{
      let task
      do{
       task=await rpc('aiStep')
       db.studio.analysis=task
       if(by('analysisBox').open)aiStatus()
       await new Promise(r=>setTimeout(r,240))
      }while(task?.state==='running')
      await reload()
    }catch(e){notice(explain(e))}finally{aiLoop=false}
 }
 function suggestion(row){
    const a=row.analysis,p=a.proposal
    return '<div class="stReview"><strong>'+esc(({auto:'自动应用',review:'待确认',accepted:'已采纳',rejected:'已跳过'})[a.state])+' · '+(a.provider==='offline'?'本机识别':esc(a.provider)+' / '+esc(a.model))+'</strong><p>'+esc([p.title,p.series,p.season?'第 '+p.season+' 季':'',p.part,...(p.editions||[]),p.episode?'第 '+p.episode+' 集':'',...p.tags].filter(Boolean).join(' · ')||'没有可靠片名')+'</p><p>'+esc(p.summary)+'</p><small>'+esc(p.reason)+'</small><div class="stActions">'+(a.state==='review'?'<button data-review="accept">采纳建议</button>'+(db.workspace?'<button data-review="correct">修正后采纳</button>':'')+'<button data-review="reject">跳过</button>':a.previous?'<button data-review="undo">撤回</button>':'')+'</div></div>'
 }
 function review(id,action){perform(async()=>{await rpc('aiReview',{id,action});await reload();showDetails(id)})}

 return {mount,categories,afterRender,details,nav,menu,action,star,place,detailPlace,rowID,sources,alias,
         cloudCard:r=>cloudCard(r),openCloud:r=>openCloud(r)}
})()
