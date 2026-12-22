'use strict'
if(window.isMoraHost){
 document.body.classList.add('moraEmbed')
 window.syncMoraPrivacy=(active,amount)=>{
   document.body.classList.toggle('protected',!!active)
   document.documentElement.style.setProperty('--mora-blur',Math.max(1,Math.min(28,Number(amount)||9))+'px')
   by('privacy').setAttribute('aria-pressed',String(!!active))
   by('privacy').innerHTML=icon(active?'eye':'show')
 }
 by('privacy').addEventListener('click',()=>rpc('blurPosters',{enabled:document.body.classList.contains('protected')}))
 window.framePanel=key=>{
   if(!db?.workspace)return
   if(['recoverLibrary','diskButton','aiButton'].includes(key)){
      if(key==='recoverLibrary'&&!by('sourcesPanel').open)by('diskButton').click()
      by(key)?.click()
   }
 }
 window.frameDownload=async(slot,path)=>{
   const data=await rpc('snapshot')
   apply(data)
   const r=db.items.find(r=>r.places.some(p=>p.slot===slot&&p.relative===path&&p.status==='available'))
   const pos=r?.places.find(p=>p.slot===slot&&p.relative===path&&p.status==='available')
   if(!pos)return false
   await rpc('playSGate',{entries:[queueEntry(r,0,pos)],replace:true})
   return true
 }
 window.frameClassic=async(action,ids)=>{
   if(action==='playCloudFolder')ids=db.items.filter(r=>r.places.some(p=>p.status==='available')).map(r=>r.id)
   if(!ids.every(key=>items.has(key)))apply(await rpc('snapshot'))
   const payload=[]
   for(const key of ids){
      const r=items.get(key), pos=r?.places.find(p=>p.status==='available')
      if(pos)payload.push(queueEntry(r,0,pos))
   }
   if(!payload.length)return false
   return await rpc(action==='revealLibraryFile'?'revealMedia':'playSGate',{entries:payload.slice(0,250),replace:true})
 }
}
