'use strict';
// Keep navigation and source actions in the same window. Only the isolated V2 target uses this layout.
const SourceBrowser=(()=>{
 let active='scan'
 const panel=()=>by('sourcesPanel')
 function go(next){
    active=next
    for(const b of by('sourceTabs').children)b.setAttribute('aria-pressed',String(b.dataset.pane===next))
    for(const section of panel().querySelectorAll('[data-source-body]'))section.hidden=section.dataset.sourceBody!==next
    panel().scrollTop=0
 }
 function mount(){
    document.body.classList.add('moraSix')
    const box=panel()
    const scan=by('scanSlot').parentElement,summary=by('taskMessage'),links=by('openRoot').parentElement
    const write=by('allowArchive').parentElement,share=by('joinDisk').parentElement
    const controls=by('scanStart').parentElement,other=by('syncDrives').parentElement
    const description=box.querySelector('.help')
    box.querySelector('h3').remove()
    description.textContent='只操作开发版的隔离目录。已导入的历史资料没有原片访问权限。'
    box.querySelector('.dialogHead').insertAdjacentHTML('afterend',
      '<div id="sourceTabs" class="seg"><button data-pane="scan">扫描入库</button><button data-pane="disks">存储位置</button><button data-pane="manage">同步与恢复</button></div>')
    const sections={}
    for(const k of ['scan','disks','manage']){
      const section=document.createElement('section')
      section.dataset.sourceBody=k;sections[k]=section;box.append(section)
    }
    sections.scan.innerHTML='<h3>选择范围</h3><p class="help">只扫描你指定的目录。新视频会自动入库，重扫时保留已确认的整理结果。</p>'
    sections.scan.append(scan,write,share,controls)
    const task=document.createElement('div')
    task.id='currentTask'
    task.append(summary,by('scanProgress'))
    task.insertAdjacentHTML('beforeend','<button id="seeScanned" hidden>在媒体库查看</button>')
    sections.scan.append(task)
    by('scanStart').textContent='扫描并入库'
    by('picker').textContent='选择目录…'
    by('scanFolder').placeholder='盘内目录，留空扫描整盘'
    links.id='sourceExamples'
    sections.scan.append(links)
    sections.disks.innerHTML='<p class="help">点击盘名查看已收录内容。模拟断开会保留资料和收藏。</p>'
    sections.disks.append(by('sourceRows'))
    sections.manage.innerHTML='<h3>跨盘收藏与分类</h3><p class="help">参与同步的盘只共享收藏、分类、成员标题和位置提示。各盘保留自己的完整资料。</p>'
    sections.manage.append(by('syncStatus'),by('conflictBox'),other)
    sections.manage.insertAdjacentHTML('beforeend','<h3>换机与恢复</h3><p class="help">使用已接入的档案在临时目录中重建，核对条目、封面、收藏与分类。当前目录不受影响。</p>')
    sections.manage.append(by('recoverLibrary'))
    by('sourceTabs').onclick=e=>{if(e.target.dataset.pane)go(e.target.dataset.pane)}
    by('seeScanned').onclick=()=>{
      const d=db.studio.disks.find(d=>d.slot===db.studio.job?.slot)
      if(d?.volume){box.close();selectVolume(d.volume)}
    }
    by('scanSlot').addEventListener('change',()=>{
      if(!db.studio.disks.find(d=>d.slot===by('scanSlot').value)?.volume)by('joinDisk').checked=false
    })
    document.querySelector('.navtitle').insertAdjacentHTML('beforeend',
       '<button class="icon" id="addSource" title="添加片源" aria-label="添加片源">'+icon('plus')+'</button>')
    by('addSource').onclick=()=>{by('diskButton').click();go('scan')}
    if(window.moraNativeSources){
        description.textContent='通过系统选择器登记范围。接回已登记的磁盘后自动核对，不扫描其他目录。'
        sections.disks.querySelector('.help').textContent='点盘名查看已收录内容。断开磁盘后保留资料和收藏。'
        links.hidden=true
        by('firstDemo').hidden=true
        by('startHere').querySelector('p').textContent='选择要收录的目录。也可由 Fetch 自动交付下载成品。'
        by('scanFolder').placeholder='请通过选择器指定范围'
        by('scanFolder').readOnly=true
        by('scanSlot').disabled=true
    }
    go(active)
 }
 function row(d,title,actions,btn){
    const count=d.volume?buckets.get(rowKey('vol',d.volume))?.ids.size||0:0
    const labels=[title]
    if(d.slot.startsWith('History')&&!d.attachedSource)labels.push('资料副本')
    if(d.volume)labels.push(count+' 项',d.joined?'同步收藏和分类':'独立存储')
    const scopes=d.scopes.map(scope=>btn('again','重扫 '+esc(scope||'整盘'),'data-scope="'+esc(scope)+'" '+(d.writable?'':'disabled'))).join('')
    return '<div class="stDevice"><div class="stActions"><span class="sourceDot '+(d.state==='connected'?'live':'')+'"></span>'+
     '<div class="sourceName">'+(count?btn('browse',esc(d.label)):'<strong>'+esc(d.label)+'</strong>')+
     '<small>'+esc(labels.join(' · '))+'</small></div>'+
     (!['offline','catalogued'].includes(d.state)&&!d.readOnly&&!d.foreign?btn('select','选目录'):'')+
     (actions?'<details class="sourceMore" data-key="'+esc(d.slot)+'"><summary aria-label="管理 '+esc(d.label)+'">管理</summary><div>'+actions+'</div></details>':'')+'</div>'+
     (scopes?'<div class="stActions sourceScopes">'+scopes+'</div>':'')+'</div>'
 }
 function update(task,running,paused){
    if(!by('seeScanned'))return
    by('seeScanned').hidden=!task||!['complete','partial'].includes(task.state)||!(task.added+task.changed+task.unchanged+task.moved)
    const disabled=!!(running||paused)
    for(const k of ['scanSlot','scanFolder','picker','allowArchive','demoSeed','demoFetch'])by(k).disabled=disabled
    if(window.moraNativeSources)by('scanSlot').disabled=true
    if(disabled)by('scanStart').disabled=true
    by('scanStart').textContent=running?'扫描中…':'扫描并入库'
    if(task?.interrupted){
      by('scanSlot').value=task.slot;by('scanFolder').value=task.scope
      if(!by('taskMessage').textContent.startsWith('上次'))by('taskMessage').prepend('上次任务已保留。')
    }
 }
 return {mount,row,go,update}
})()
