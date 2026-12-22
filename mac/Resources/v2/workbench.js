'use strict';
// Every action operates on the new workspace's volume slots. Never expose a free-form system path.
function setupWorkbench({button,box,show,perform,confirmAction,explain,reload}){
 document.body.classList.add('workbench')
 document.querySelector('.lab').textContent=window.moraNativeSources?'Frame':'隔离工作版'
 by('aiButton').insertAdjacentHTML('beforebegin',button('Fetch','fetchOpen'))
 by('sourcesPanel').querySelector('.help').textContent='这里的盘都在本机隔离目录。历史条目只带资料和封面，操作不会影响真实硬盘。'
 by('sourcesPanel').querySelector('.stActions').insertAdjacentHTML('beforeend',button('换机与恢复','recoverLibrary'))
 if(window.moraNativeSources){
   by('recoverBox')?.querySelector('h3')?.replaceChildren('已有档案')
   by('sourcesPanel').querySelector('.help').textContent='仅访问已授权的盘和目录。'
 }
 by('demoFetch').textContent='示例入库'
 by('editor').querySelector('.help').textContent='手工修改会写入所选磁盘的资料档案。移除补充链接会保留原始来源。'
 by('provider').insertAdjacentHTML('afterbegin','<option value="mlx">本机 Qwen3 · 离线</option>')
 document.body.insertAdjacentHTML('beforeend',
  box('recoverBox','换机与恢复',
   '<p class="help">预演会在空白环境中只读取所选磁盘的档案、封面与共享清单。不会重置当前片库或复制原片。</p>'+
   '<h3>已接入的磁盘</h3><div id="recoveryOptions"></div>'+
   '<div class="stActions">'+button('预演换机','tryRecovery',true)+'<span class="stDim">不迁移播放进度</span></div>'+
   '<section id="restoreResult" role="status"></section><h3>可接入的档案</h3><div id="recoveryPending"></div>'+
   '<div class="stActions">'+button('只读接入所选档案','restoreSelected')+'</div>')+
  box('correctionBox','修正后采纳',
   '<p class="help">将改过的建议保存到相应磁盘。已有的手工字段受保护，可在「整理资料」中修改。</p>'+
   '<form id="correctionForm" class="wbForm"><label>展示标题<input id="correctName" maxlength="240"></label>'+
   '<label>系列<input id="correctSeries" maxlength="220"></label>'+
   '<div class="stActions"><label>季<input type="number" min="1" max="999" id="correctSeason"></label><label>集<input type="number" min="1" max="9999" id="correctEpisode"></label><label class="grow">分篇<input id="correctPart" placeholder="上、中、下或特别篇" maxlength="20"></label></div>'+
   '<label>标签<input id="correctTags" maxlength="450" placeholder="用逗号分隔"></label><button class="primary" id="applyCorrection">保存修正</button></form>'))
 const result=by('restoreResult')
 by('recoverLibrary').onclick=()=>perform(async()=>{
   const rows=db.studio.disks.filter(d=>d.state==='connected')
   by('recoveryOptions').innerHTML=rows.map(d=>'<label class="stCheck"><input type="checkbox" checked value="'+esc(d.slot)+'">'+esc(d.label)+'<span class="stDim"> · '+(buckets.get(rowKey('vol',d.volume))?.ids.size||0)+' 项'+(d.joined?' · 参与同步':' · 独立盘')+'</span></label>').join('')||'<p class="help">暂时没有可用档案</p>'
   by('tryRecovery').disabled=!rows.length
   result.textContent=''
   by('recoveryPending').textContent='读取中…'
   by('restoreSelected').hidden=true
   show('recoverBox')
   if(window.moraNativeSources){
      by('recoveryPending').textContent='在「扫描入库」中选择目录，选择「只读接入已有档案」即可读取随盘保存的盘号、别名和档案，以及已同步的收藏和分类。'
      return
   }
   const info=await rpc('recoveryPreview')
   by('recoveryPending').innerHTML=(info.available.map(d=>'<label class="stCheck"><input type="checkbox" data-token="'+esc(d.token)+'" value="'+esc(d.slot)+'">'+esc(d.label)+' · '+d.count+' 个位置 · 第 '+d.generation+' 代</label>').join('')||'<p class="help">没有未登记的档案。如需恢复，请先将隔离档案放在空闲模拟盘的 .frame-meta 目录中。</p>')+
     info.invalid.map(k=>'<p class="help">'+esc(k)+' 的档案无效或重复，未加载。</p>').join('')
   by('restoreSelected').hidden=!info.available.length
 })
 by('tryRecovery').onclick=()=>perform(async()=>{
   const slots=[...by('recoveryOptions').querySelectorAll('input:checked')].map(e=>e.value)
   if(!slots.length){result.textContent='请选择要携带的磁盘。';return}
   result.textContent='正在从独立目录重建…';by('tryRecovery').disabled=true
   try{
     const r=await rpc('rehearseRecovery',{slots})
     result.innerHTML='<strong>恢复预演完成</strong><div class="wbStats">'+[['完整条目',r.items],['仅清单',r.stubs],['封面',r.fullCovers],['收藏',r.favorites],['分类与合集',r.groups],['成员关系',r.memberships]].map(([k,v])=>'<span>'+k+' '+v+'</span>').join('')+'</div><p class="help">历史候选 '+r.candidates+'　旧键 '+r.legacyKeys+'　冲突 '+r.conflicts+'　进度 '+r.progress+'</p>'
     if(r.driveCodes?.length){
       const ids=document.createElement('p')
       ids.className='help'
       ids.textContent='已恢复盘号　'+r.driveCodes.join('、')
       result.append(ids)
     }
   }catch(e){result.textContent=explain(e)}finally{by('tryRecovery').disabled=false}
 })
 by('restoreSelected').onclick=()=>perform(async()=>{
   const checks=[...by('recoveryPending').querySelectorAll('input:checked')]
   if(!checks.length){notice('请选择已有档案');return}
   if(!await confirmAction('接入后只读加载所选档案。收藏、分类和成员标题会与其他参与盘合并。确认继续？'))return
   apply(await rpc('recoverSet',{slots:checks.map(e=>e.value),tokens:Object.fromEntries(checks.map(e=>[e.value,e.dataset.token])),confirm:true,join:true}))
   by('recoverBox').close()
 })
 by('fetchOpen').onclick=()=>perform(()=>rpc('showFetch'))
 window.correctSuggestion=r=>{
    const p=r.analysis.proposal
    for(const [field,value] of Object.entries({Name:p.title,Series:p.series,Season:p.season,Episode:p.episode,Part:p.part,Tags:p.tags.join('，')}))by('correct'+field).value=value||''
    by('correctionForm').onsubmit=e=>{
     e.preventDefault()
     perform(async()=>{
       const v=k=>by('correct'+k).value.trim()
       await rpc('aiReview',{id:r.id,action:'accept',correction:{title:v('Name'),series:v('Series'),part:v('Part'),episode:+v('Episode')||null,season:+v('Season')||null,tags:v('Tags').split(/[,，]/).filter(Boolean)}})
       by('correctionBox').close();await reload();showDetails(r.id)
     })
    }
    show('correctionBox')
 }
}
