'use strict'
// The catalog computes groups from all registered locations, including offline metadata.
// Actions carry the revision seen by the user, never a filesystem path.
const DuplicatePanel=(()=>{
 const names={exact:'可关联',review:'待核对',version:'可能的版本',linked:'已关联',ignored:'已保留独立'}
 const notes={
  exact:'文件指纹、原始来源与媒体编号一致。之后收录的同类副本会自动归到同一条目。',
  review:'文件指纹相同。请核对资料和来源，冲突解决前不会自动关联。',
  version:'编号、片名或季集相同，但文件不同。请比较时长、分辨率和来源，这些版本会各自保留。',
  linked:'每组共用一张卡片。接入后可在详情中选择播放位置，断开仍保留资料。',
  ignored:'已选择保持独立的记录。恢复检查只会重新列出这些记录。'
 }
 const actions={merge:'关联位置',undo:'撤销关联',ignore:'保持独立',restore:'恢复检查'}
 const questions={
  merge:'确认将这两个位置关联到同一条目？收藏、分类及各位置的资料都会保留。不会改动原文件。',
  undo:'将所选位置单独显示为一张卡片？两条都会保留当前收藏和分类。原文件保持不动。',
  ignore:'保留独立条目并移出待核对列表？之后可在「已保留独立」中恢复检查。',
  restore:'重新将本组列入检查结果？不会自动合并。'
 }
 let hooks,groups=[],tab='exact',busy=false,sequence=0
 function setup(api){
  hooks=api
  document.body.insertAdjacentHTML('beforeend',api.box('duplicates','重复检查',
   '<div class="dupToolbar"><span id="dupCount" aria-live="polite"></span><input type="search" id="dupSearch" placeholder="搜索标题、编号或磁盘" aria-label="筛选重复检查结果"><button id="titleReview">译名检查</button><button id="dupRefresh">重新检查</button></div>'+
   '<div id="dupTabs" role="group" aria-label="检查结果"></div>'+
   '<div id="dupNote" class="help"></div><div id="dupList"></div>'+
   '<div class="dupFoot" role="status" id="dupMessage">仅比对片库记录，检查不会删除或移动文件。</div>'))
  document.body.insertAdjacentHTML('beforeend',api.box('translations','译名检查',
   '<div id="translationCount" class="help" role="status"></div><div class="dupToolbar">'+
   '<button id="pendingTitles">待核对</button><button id="fixedTitles">已修正</button><span></span>'+
   '<input type="search" id="translationQuery" placeholder="搜索编号、原文或译名" aria-label="筛选译名检查结果"></div>'+
   '<div id="titleRows"></div>'))
  by('titleReview').onclick=reviewTitles
  by('dupRefresh').onclick=()=>refresh(false)
  by('dupSearch').oninput=()=>render(true)
  by('dupTabs').onclick=e=>{
   const key=e.target.closest('[data-tab]')?.dataset.tab
   if(!key||busy)return
   tab=key;render(true)
  }
  by('dupList').onclick=e=>handle(e.target.closest('button'))
  by('duplicates').onclose=()=>{sequence++;groups=[]}
 }
 async function reviewTitles(){
  const dialog=by('translations'),out=by('titleRows'),summary=by('translationCount'),query=by('translationQuery')
  out.replaceChildren();query.value='';summary.textContent='正在核对片库中的原文和译名…'
  dialog.showModal()
  try{
   const {counts,rows}=await rpc('titleReview')
   if(!dialog.open)return
   let pending=counts.pending>0||counts.fixed===0
   const messages={missing:'译名缺少编号',conflict:'编号与原文不符',ambiguous:'原始资料有多个编号',invalid:'缺少有效译名',
    'no-source':'缺少可验证的原文',promotion:'译名含推广语',manual:'手动修正',code:'已补回编号',
    cleanup:'已清理推广语',meaning:'已纠正译文',replaced:'已纠正编号与译文',combined:'已补回编号并整理译文'}
   summary.textContent='共 '+counts.total+' 条译名　·　原文有编号 '+counts.coded+' 条　·　无编号 '+counts.uncoded+' 条'
   by('pendingTitles').textContent='待核对 '+counts.pending
   by('fixedTitles').textContent='已修正 '+counts.fixed
   function draw(){
    by('pendingTitles').setAttribute('aria-pressed',String(pending))
    by('fixedTitles').setAttribute('aria-pressed',String(!pending))
    const q=query.value.trim().toLowerCase()
    const matches=rows.filter(r=>(pending?r.pending:r.fixed)&&[r.serial,r.title,r.source].join(' ').toLowerCase().includes(q))
    out.innerHTML=matches.map(r=>{
     const label=pending?(r.note||messages[r.state]||'需核对译文'):messages[r.reason]||'已修正'
     return '<article class="dupCard"><div class="dupHeading"><b>'+esc(r.serial)+'</b><span>'+esc(label)+'</span></div>'+
      '<strong>'+esc(r.title)+'</strong><p>'+esc(r.source)+'</p><button data-translation="'+esc(r.item)+'">详情</button></article>'
    }).join('')||'<div class="dupEmpty">'+(q?'没有匹配项':pending?'暂无待核对的译名':'暂无修正记录')+'</div>'
    out.scrollTop=0
   }
   by('pendingTitles').onclick=()=>{pending=true;draw()}
   by('fixedTitles').onclick=()=>{pending=false;draw()}
   query.oninput=draw
   out.onclick=e=>{const id=e.target.closest('[data-translation]')?.dataset.translation;if(id&&items.has(id))showDetails(id)}
   dialog.onclose=()=>{
    query.oninput=out.onclick=by('pendingTitles').onclick=by('fixedTitles').onclick=null
    out.replaceChildren()
   }
   draw()
  }catch(e){summary.textContent=hooks.explain(e)}
 }
 function entry(e,index){
  const place=items.get(e.id)?.places.find(p=>p.id===e.location)
  const label=e.reference?'仅资料':place?.status==='available'?'可播放':nameMap[place?.status]||'离线'
  const timing=[e.width&&e.height?e.width+' × '+e.height:'',time(e.seconds),size(e.bytes)].filter(Boolean)
  const origin=[e.creator?'@'+e.creator:'',e.series,e.season?'第 '+e.season+' 季':'',e.episode?'第 '+e.episode+' 集':'',e.translated?'保留译名':'',...e.tags].filter(Boolean)
  return '<div class="dupEntry"><div><strong>'+esc(e.name)+'</strong>'+
    '<div class="dupMeta"><b>'+esc(e.disk)+'</b><span>'+esc(label)+'</span>'+(e.favorite?'<span class="dupStar">★ 已收藏</span>':'')+
    timing.map(v=>'<span>'+esc(v)+'</span>').join('')+'</div>'+
    '<small>'+esc(origin.join(' · '))+(origin.length?'　':'')+'SHA-256　'+esc(e.prefix)+'…</small></div>'+
    '<div class="dupButtons"><button data-index="'+index+'" data-do="details">详情</button>'+
    (e.undo?'<button data-index="'+index+'" data-do="undo">撤销关联</button>':'')+'</div></div>'
 }
 function card(g,i){
  const first=g.entries[0]
  const label=g.label||first.serial||first.name
  const auto=g.entries.some(e=>e.automatic)
  const enabled=g.action==='merge'&&g.entries[1]?.writable
  return '<div class="dupCard" data-group-index="'+i+'">'+
   '<div class="dupHeading"><b>'+esc(label)+'</b><span>'+esc(g.kind==='linked'?(g.edition?'同一作品 · '+g.entries.length+' 个版本':(auto?'自动关联':'已关联')+' · '+g.entries.length+' 处位置'):g.reason)+'</span></div>'+
   g.entries.map(entry).join('')+
   (g.kind==='linked'?'':'<div class="dupButtons dupDecide">'+
     (g.kind==='ignored'?'<button data-do="restore">恢复检查</button>':'<button data-do="ignore">保持独立</button>')+
     (g.action==='merge'?'<button data-do="merge" class="primary" '+(enabled?'':'disabled')+'>关联位置</button>':'')+'</div>')+
   '</div>'
 }
 function render(reset){
  const list=by('dupList'),top=list.scrollTop
  const query=by('dupSearch').value.trim().toLowerCase()
  const hits=groups.map((g,i)=>({g,i})).filter(({g})=>!query||g.entries.some(e=>
    [g.label,e.name,e.serial,e.disk,e.series,e.prefix,e.creator].join(' ').toLowerCase().includes(query)))
  const tabs=by('dupTabs')
  if(!tabs.children.length)tabs.innerHTML=Object.keys(names).map(k=>'<button data-tab="'+k+'">'+names[k]+' <span></span></button>').join('')
  for(const button of tabs.children){
   const k=button.dataset.tab
   button.setAttribute('aria-pressed',String(tab===k))
   button.querySelector('span').textContent=hits.filter(({g})=>g.kind===k).length
  }
  const rows=hits.filter(({g})=>g.kind===tab)
  by('dupNote').textContent=notes[tab]
  list.innerHTML=rows.map(({g,i})=>card(g,i)).join('')||'<div class="dupEmpty">'+esc(query?'没有匹配记录':tab==='exact'?'没有需要关联的相同文件':'这个分组没有记录')+'</div>'
  list.scrollTop=reset?0:top
 }
 function inform(text){by('dupMessage').textContent=text}
 async function refresh(first){
  const id=++sequence
  by('dupRefresh').disabled=true
  try{
   const result=await rpc('duplicates')
   if(!by('duplicates').open||id!==sequence)return
   groups=result.groups
   if(first)tab=['exact','review','linked','version','ignored'].find(k=>groups.some(g=>g.kind===k))||'exact'
   by('dupCount').textContent='已核对全部 '+result.items.toLocaleString('en-US')+' 项'
   render(first)
  }catch(e){inform(hooks.explain(e))}
  finally{if(id===sequence)by('dupRefresh').disabled=false}
 }
 function open(){
  by('dupSearch').value=''
  by('dupList').replaceChildren()
  by('dupCount').textContent='正在比对片库…'
  inform('对比已登记的文件指纹与来源，不扫描硬盘，不改动原文件。')
  by('duplicates').showModal()
  refresh(true)
 }
 async function handle(button){
  if(!button||busy||by('dupRefresh').disabled)return
  const g=groups[Number(button.closest('[data-group-index]').dataset.groupIndex)]
  const action=button.dataset.do,e=g?.entries[Number(button.dataset.index)]
  if(!g)return
  if(action==='details'){
   if(!e||!items.has(e.id)){inform('资料已更新，请重新检查。');return}
   showDetails(e.id);return
  }
  if(!questions[action])return
  busy=true
  try{
   if(!await hooks.confirmAction(questions[action]))return
   const done=await rpc('duplicates',{action,token:g.token,revision:g.revision,location:e?.location,confirm:true})
   if(!done)return
   await hooks.reload()
   await refresh(false)
   inform('已完成「'+actions[action]+'」。原文件未改动。')
  }catch(error){
   const message={'playing-location':'这个位置正在播放，请结束播放后再操作。',stale:'资料已经变化，请重新核对。','target-changed':'文件属性已变化，请先重扫该位置。','manual-conflict':'现有整理资料冲突，已保留两条记录。'}
   inform(message[String(error)]||hooks.explain(error))
   await refresh(false)
  }finally{busy=false}
 }
 return {setup,open}
})()
