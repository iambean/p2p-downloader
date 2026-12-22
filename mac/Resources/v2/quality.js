'use strict'
// Display buckets only. Never round or replace the stored dimensions.
const FrameQuality=(()=>{
 const tiers=[
  {key:'4320',label:'8K',widths:[7680,8192]},
  {key:'2160',label:'4K',widths:[3840,4096]},
  {key:'1440',label:'1440p',widths:[2560]},
  {key:'1080',label:'1080p',widths:[1920]},
  {key:'720',label:'720p',widths:[1280]}
 ]
 const names=new Map(tiers.map(({key,label})=>[key,label]))
 const shapes={standard:'标准画幅',wide:'宽银幕'}
 const tolerance=8

 function dimensions(row,place){
  // Prefer one complete pair from the selected version. An incomplete pair is unknown.
  const t=place?.technical
  const source=t&&(t.width!=null||t.height!=null)?t:row
  const w=Number(source.width),h=Number(source.height)
  return Number.isSafeInteger(w)&&Number.isSafeInteger(h)&&w>0&&h>0 ? [w,h] : null
 }
 function classify(row,place){
  const dims=dimensions(row,place)
  if(!dims)return 'unknown'
  const [w,h]=dims
  if(h>w)return w<720?'portrait-other':w+'x'+h
  if(h<720)return 'other'
  for(const tier of tiers){
   if(!tier.widths.some(width=>Math.abs(w-width)<=tolerance))continue
   if(Math.abs(h-Number(tier.key))<=tolerance)return tier.key+'-standard'
   // Cinema crops retain the encoded width. Keep unusual or very long strips separate.
   if(w/h>=2&&w/h<=2.8)return tier.key+'-wide'
  }
  return h===720?'720-standard':w+'x'+h
 }
 function parent(key){
  const prefix=key.split('-',1)[0]
  return names.has(prefix)?prefix:key
 }
 function matches(key,filter){
  return !filter||filter===key||filter===parent(key)
 }
 function option(key){
  if(key==='')return {label:'全部清晰度',section:0}
  if(key==='unknown')return {label:'未知分辨率',section:4,order:1}
  if(key==='other')return {label:'其他',section:4,order:0}
  if(key==='portrait-other')return {label:'其他',section:3,portrait:true,order:0}
  const tier=parent(key)
  if(names.has(tier)){
   const shape=shapes[key.slice(tier.length+1)]
   return {label:names.get(tier),section:1,order:-Number(tier),shape}
  }
  const [w,h]=key.split('x').map(Number)
  return {label:w+' × '+h,section:h>w?3:2,portrait:h>w,order:-w,secondary:-h}
 }
 function label(key,short=false){
  const info=option(key)
  if(info.portrait)return info.label+(short?' 竖屏':' · 竖屏')
  if(!info.shape)return info.label
  return info.label+(short?' '+info.shape.replace('标准画幅','标准'):' · '+info.shape)
 }
 function groups(counts,selected){
  const root=new Set([...counts.keys(),selected].map(parent))
  return [...root].map(key=>{
   const children=[]
   if(names.has(key)){
    for(const shape in shapes){
     const child=key+'-'+shape
     if(counts.has(child)||selected===child)children.push(child)
    }
    if(children.length===1&&children[0]===key+'-standard'&&selected!==children[0])children.length=0
   }
   return {key,...option(key),children}
  }).sort((a,b)=>a.section-b.section||a.order-b.order||a.secondary-b.secondary)
 }
 return {classify,dimensions,option,parent,matches,label,groups}
})()
if(typeof module!=='undefined'&&module.exports)module.exports=FrameQuality
