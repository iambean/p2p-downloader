'use strict';
// Keep the draft separate from refreshes and from the full metadata editor.
function editItemTags(row,explain){
 if(!row?.tagToken||by('itemTagsDialog'))return;
 const dialog=document.createElement('dialog');
 dialog.id='itemTagsDialog';dialog.className='stBox';
 dialog.setAttribute('aria-labelledby','itemTagsTitle');
 dialog.innerHTML='<form><div class="dialogHead"><h2 id="itemTagsTitle">编辑标签</h2>'+
  '<button type="button" class="icon" data-dismiss aria-label="关闭">'+icon('close')+'</button></div>'+
  '<p id="taggedTitle"></p><div id="chosenItemTags" aria-label="当前标签"></div>'+
  '<div class="stActions"><input id="itemTagText" maxlength="500" placeholder="输入标签，按回车添加" aria-label="新标签" autocomplete="off">'+
  '<button type="button" id="addItemTag">添加</button></div>'+
  '<p class="help">可用逗号分隔多个标签。点击已选标签即可移除。</p>'+
  '<div id="usedTagsArea"><h3>用过的标签</h3><div id="usedItemTags"></div></div>'+
  '<p id="tagSyncNote" class="help"></p><p id="itemTagError" role="alert"></p>'+
  '<div class="stActions"><button type="button" id="emptyItemTags">全部移除</button><span class="spacer"></span>'+
  '<button type="button" data-dismiss>取消</button><button class="primary" id="saveItemTags">保存</button></div></form>';
 document.body.append(dialog);
 const input=by('itemTagText'), error=by('itemTagError'), save=by('saveItemTags');
 const normalize=s=>s.normalize('NFC').trim(),key=s=>normalize(s).toLowerCase();
 const draft=new Map(row.tags.map(t=>[key(t),t]));
 const known=[...new Set(db.items.flatMap(r=>r.tags||[]))].sort(sort.compare);
 by('taggedTitle').textContent=row.name;
 by('taggedTitle').title=row.name;
 by('tagSyncNote').textContent=row.tagConflict?'盘上标签已更改。确认保存将使用当前选择。':
  row.tagsPending||row.places.some(p=>!db.studio.disks.find(d=>d.volume===p.volume)?.writable)?
  '离线或只读的资料会先保存在本机，等待可写时同步。':'';
 if(row.tagConflict)save.textContent='确认覆盖';
 function chip(t,remove){
  const b=document.createElement('button');
  b.type='button';b.textContent=remove?t+' ×':t;
  b.setAttribute('aria-label',(remove?'移除 ':'添加 ')+t);
  b.onclick=()=>{if(remove)draft.delete(key(t));else draft.set(key(t),t);paint();input.focus()};
  return b
 }
 function paint(){
  error.textContent='';
  by('chosenItemTags').replaceChildren(...Array.from(draft.values(),t=>chip(t,true)));
  by('emptyItemTags').disabled=!draft.size&&!input.value;
  const available=known.filter(t=>!draft.has(key(t)));
  by('usedTagsArea').hidden=!available.length;
  by('usedItemTags').replaceChildren(...available.map(t=>chip(t,false)))
 }
 function add(){
  const parts=input.value.split(/[,，、\r\n]/u).map(normalize).filter(Boolean);
  const next=new Map(draft);
  for(const s of parts)if(!next.has(key(s)))next.set(key(s),s);
  if(next.size>30||[...next.values()].some(s=>[...s].length>40)||[...[...next.values()].join('，')].length>500){
   error.textContent='最多 30 个标签，每个限 40 个字，总长度不超过 500 个字。';return false
  }
  for(const [k,t] of next)draft.set(k,t);
  input.value='';paint();input.focus();return true
 }
 by('addItemTag').onclick=add;
 input.oninput=()=>{by('emptyItemTags').disabled=!draft.size&&!input.value};
 input.onkeydown=e=>{if(e.key==='Enter'&&!e.isComposing&&e.keyCode!==229){e.preventDefault();add()}};
 by('emptyItemTags').onclick=()=>{draft.clear();input.value='';paint();input.focus()};
 dialog.onclose=()=>dialog.remove();
 dialog.querySelector('form').onsubmit=async e=>{
  e.preventDefault();if(save.disabled||!add())return;
  save.disabled=true;
  try{
    const data=await rpc('itemTags',{id:row.id,token:row.tagToken,tags:[...draft.values()].join('，'),confirm:!!row.tagConflict});
    dialog.close();apply(data);
    const updated=items.get(row.id);
    if(updated?.tagsPending)notice('标签已保存在本机，等待同步到原盘')
  }catch(err){error.textContent=explain(err);save.disabled=false}
 };
 paint();dialog.showModal();input.focus()
}
