// Run with node --test mac/Tests/FrameV2/favorites.test.cjs
const {test}=require('node:test')
const assert=require('node:assert/strict')
const fs=require('node:fs')
const vm=require('node:vm')
const source=fs.readFileSync(require('node:path').resolve(__dirname,'../../Resources/v2/studio.js'),'utf8')

function harness(){
 const rows=new Map(['a','b'].map(id=>[id,{id,favorite:false}]))
 const ids=new Set(),requests=[],errors=[],counts={},buttons={},tree={dataset:{last:'true'}}
 tree.querySelector=()=>counts
 const results={querySelector:key=>buttons[key.includes('"a"')?'a':'b']}
 for(const id of rows.keys())buttons[id]={setAttribute(k,v){this[k]=String(v)}}
 const ctx={window:{},items:rows,view:{scope:'all'},db:{session:'s',revision:1,studio:{saved:['Local']}},
  group:()=>({ids}),CSS:{escape:t=>t},selected:null,by:k=>({tree,results})[k],
  notice:message=>errors.push(message),read:()=>{},render:()=>{},selectedAnchor:()=>null,
  rpc:(method,params)=>new Promise((resolve,reject)=>requests.push({method,...params,
    save:()=>resolve({...params,pending:[],saved:['Local'],revision:requests.length+1,session:'s'}),reject}))}
 const ui=vm.runInNewContext(source+'\nStudioUI',ctx)
 return {ui,rows,ids,buttons,counts,requests,errors}
}
test('the click updates the actual star and count before disk acknowledgement, without a snapshot',async()=>{
 const h=harness(),done=h.ui.star('a')
 assert.equal(h.buttons.a['aria-pressed'],'true')
 assert.equal(Number(h.counts.textContent),1)
 assert.deepEqual([...h.ids],['a'])
 h.requests[0].save()
 await done
 assert.deepEqual(h.requests.map(r=>r.method),['favorite'])
 assert.equal(h.rows.get('a').favorite,true)
})
test('a rapid reversal is serialized per item, independent items remain responsive',async()=>{
 const h=harness(),first=h.ui.star('a')
 h.ui.star('a')
 const other=h.ui.star('b')
 assert.equal(h.requests.length,2)
 assert.deepEqual([...h.ids],['b'])
 h.requests[0].save();h.requests[1].save()
 await new Promise(setImmediate)
 assert.equal(h.requests[2].selected,false)
 h.requests[2].save()
 await Promise.all([first,other])
 assert.equal(h.buttons.a['aria-pressed'],'false')
 assert.equal(h.buttons.b['aria-pressed'],'true')
 assert.equal(h.ids.size,1)
})
test('three quick clicks coalesce, and an error restores the last committed value',async()=>{
 const h=harness(),done=h.ui.star('a')
 h.ui.star('a');h.ui.star('a')
 assert.equal(h.requests.length,1)
 h.requests[0].save();await done
 assert.equal(h.requests.length,1)
 const again=h.ui.star('a')
 assert.equal(h.ids.size,0)
 h.requests[1].reject('no-writable-volume')
 await again
 assert.equal(h.ids.size,1)
 assert.equal(h.buttons.a['aria-pressed'],'true')
 assert.ok(h.errors.length)
})
