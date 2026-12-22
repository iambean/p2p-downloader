const {test}=require('node:test')
const assert=require('node:assert/strict')
const q=require('../../Resources/v2/quality.js')
const key=(width,height)=>q.classify({width,height})

test('1080p includes only the intended standard variants and cinema crops',()=>{
 for(const [w,h] of [[1920,1080],[1924,1080],[1920,1074],[1920,1078],[1912,1072],[1928,1088]]){
  assert.equal(key(w,h),'1080-standard')
 }
 for(const [w,h] of [[1920,816],[1920,812],[1920,800],[1916,796]]){
  assert.equal(key(w,h),'1080-wide')
  assert.ok(q.matches(key(w,h),'1080'))
  assert.ok(q.matches(key(w,h),'1080-wide'))
  assert.ok(!q.matches(key(w,h),'1080-standard'))
 }
 for(const [w,h] of [[1920,1071],[1920,1128],[1911,1079],[1929,1080],[1536,864],[1920,1000]]){
  assert.equal(key(w,h),w+'x'+h)
 }
})
test('720 cutoff stays strict and vertical files never fall into horizontal buckets',()=>{
 assert.equal(key(1282,720),'720-standard')
 assert.equal(key(1024,720),'720-standard')
 assert.equal(key(1920,719),'other')
 assert.equal(key(1280,716),'other')
 for(const [w,h] of [[720,1280],[720,960],[1080,1506],[1080,1920],[2160,3840],[576,1280]]){
  const k=key(w,h)
  assert.ok(q.option(k).portrait)
  assert.ok(q.label(k).includes('竖屏'))
  assert.ok(!q.matches(k,'720')&&!q.matches(k,'1080'))
 }
})
test('higher tiers separate standard, wide and unrecognized shapes',()=>{
 for(const [w,h,wideH] of [[2560,1440,1080],[3840,2160,1600],[4096,2160,1716],[7680,4320,3200],[8192,4320,3400]]){
  assert.equal(key(w,h),h+'-standard')
  assert.equal(key(w,wideH),h+'-wide')
 }
 assert.equal(key(3840,910),'3840x910')
 assert.equal(key(2560,1480),'2560x1480')
})
test('metadata comes from one version and remains unchanged',()=>{
 const row={width:1920,height:1080},place={technical:{width:1916,height:796}}
 assert.equal(q.classify(row,place),'1080-wide')
 assert.deepEqual(q.dimensions(row,place),[1916,796])
 assert.deepEqual(place.technical,{width:1916,height:796})
 assert.equal(q.classify(row,{technical:{width:1280}}),'unknown')
 assert.equal(q.classify(row,{}),'1080-standard')
 for(const x of [0,null,-5,NaN,undefined,23.5,Infinity])assert.equal(key(x,1080),'unknown')
})
test('menu lists just populated options, keeping a narrowed active filter available',()=>{
 const counts=new Map([['',21],['720-standard',1],['1080-wide',7],['1080-standard',8],['720x1280',1],['other',1],['unknown',1],['1440-standard',1],['2160-standard',1]])
 const opts=q.groups(counts,'')
 assert.deepEqual(opts.map(o=>o.key),['','2160','1440','1080','720','720x1280','other','unknown'])
 assert.deepEqual(opts.find(o=>o.key==='1080').children,['1080-standard','1080-wide'])
 assert.deepEqual(opts.find(o=>o.key==='720').children,[])
 assert.deepEqual(q.groups(new Map([['',0]]),'1080-wide')[1].children,['1080-wide'])
 assert.equal(q.label('1080-wide'),'1080p · 宽银幕')
})
