#if PLAYERQA
import AppKit
import WebKit
import AVFoundation
import P2PCore

@MainActor
func verifyIntegrated(_ app:AppDelegate,model:AppModel,window:NSWindow) async {
    let host=model.frame,root=FrameProfile.root,lib=host.library
    let web=lib.web, play=lib.playback, dir=root.appendingPathComponent("checks")
    let seeded=FileManager.default.fileExists(atPath:dir.appendingPathComponent("metadata-only").path)
    var stage="start", checks=[String]()
    func log(_ msg:String){ print(msg);fflush(stdout) }
    func mark(_ s:String){ log("PASS "+s);checks.append(s) }
    func act(_ js:String,_ view:WKWebView?=nil)async throws {
        _=try await (view ?? web).evaluateJavaScript("(()=>{\(js);return true})()")
    }
    func wait(_ title:String,_ js:String,_ view:WKWebView?=nil,_ seconds:Double=12)async throws{
        stage=title
        let timeout=ProcessInfo.processInfo.systemUptime+seconds
        while ProcessInfo.processInfo.systemUptime<timeout{
            if (try? await (view ?? web).evaluateJavaScript("Boolean(\(js))") as? Bool)==true{mark(title);return}
            try await Task.sleep(nanoseconds:100_000_000)
        }
        throw LibraryProcess.Failure.badReply
    }
    // Include the independent WebKit backing surface at its actual NSView coordinates.
    func capture(_ name:String, surface:WKWebView?=nil) async throws{
        guard !seeded,let content=window.contentView else{return}
        try await Task.sleep(nanoseconds:420_000_000)
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        guard let bitmap=content.bitmapImageRepForCachingDisplay(in:content.bounds) else{throw LibraryProcess.Failure.badReply}
        content.cacheDisplay(in:content.bounds,to:bitmap)
        let snapshot=try await surface?.takeSnapshot(configuration:nil)
        let image=NSImage(size:content.bounds.size)
        image.lockFocus()
        bitmap.draw(in:content.bounds)
        if let surface,let snapshot {
            let rect=surface.convert(surface.bounds,to:nil)
            snapshot.draw(in:rect)
        }
        image.unlockFocus()
        guard let data=image.tiffRepresentation,let png=NSBitmapImageRep(data:data)?.representation(using:.png,properties:[:]) else{throw LibraryProcess.Failure.badReply}
        try png.write(to:dir.appendingPathComponent(name+".png"))
    }
    func verifyPlayer(_ label:String)async throws{
        try await wait(label,"playerState==='playing'")
        guard let av=play.player,av.isMuted,play.hiddenPlayerAttached else {throw LibraryProcess.Failure.badReply}
        let stream=AVPlayerItemVideoOutput(pixelBufferAttributes:nil)
        av.currentItem?.add(stream)
        var count=0
        for _ in 0..<75 {
            let time=av.currentTime()
            if stream.hasNewPixelBuffer(forItemTime:time),let b=stream.copyPixelBuffer(forItemTime:time,itemTimeForDisplay:nil),CVPixelBufferGetWidth(b)>0 {count+=1}
            if count>3 {break}
            try await Task.sleep(nanoseconds:65_000_000)
        }
        guard count>3 else{throw LibraryProcess.Failure.badReply}
        mark(label+" 4 decoded frames")
        av.currentItem?.remove(stream);play.stop()
        try await wait("player closed","!playerBusy()")
    }
    func switchClassic()async throws -> WKWebView{
        host.choose("classic")
        for _ in 0..<70{
            if let c=host.classic, c.window === window{return c}
            try await Task.sleep(nanoseconds:100_000_000)
        }
        throw LibraryProcess.Failure.badReply
    }
    do{
        log("START Mora integration")
        host.choose("v2")
        window.setContentSize(NSSize(width:1180,height:778))
        try await wait("Frame V2 ready","db?.workspace&&window.isMoraHost&&typeof window.frameDownload==='function'&&by('diskButton')",nil,22)
        guard web.window === window,window.alphaValue==0 else{throw LibraryProcess.Failure.badReply}
        mark("same Mora window")
        try await act("window.hit=q=>{const n=document.querySelector(q);if(!n||n.disabled)throw Error(q);n.click()}")
        if seeded && FileManager.default.fileExists(atPath:dir.appendingPathComponent("favorite-performance").path) {
            try await act("activate('all');view.size=100;render(true)")
            try await wait("large catalog loaded", "db.items.length>1000 && currentPage.length===100 && !photoWaiting && !polling",nil,45)
            var samples=[[String:Any]](), browsing=[[String:Any]]()
            for width in [1180,720] {
                window.setContentSize(NSSize(width:CGFloat(width),height:660))
                try await Task.sleep(nanoseconds:350_000_000)
                for _ in 0..<4 {
                    let result=try await web.callAsyncJavaScript("""
                      const scroll=by('scroll')
                      scroll.scrollTop=350
                      const button=by('results').querySelector('.star:not(:disabled)')
                      const id=button.dataset.star, before=items.get(id).favorite, count=buckets.get('stars').ids.size
                      const anchor=scroll.scrollTop, top=by('tree').scrollTop
                      const original=StudioUI.star
                      let request
                      StudioUI.star=key=>request=original(key)
                      const start=performance.now()
                      try{button.click()}finally{StudioUI.star=original}
                      const immediate=button.getAttribute('aria-pressed')===String(!before)
                      const click=performance.now()-start
                      await request
                      const saved=performance.now()-start
                      const changed=items.get(id).favorite!==before && buckets.get('stars').ids.size===count+(before?-1:1)
                      const delta=Math.max(Math.abs(scroll.scrollTop-anchor),Math.abs(by('tree').scrollTop-top))
                      return {width:innerWidth,click,saved,immediate,changed,delta,sameNode:button.isConnected}
                    """,arguments:[:],in:nil,contentWorld:.page)
                    guard let sample=result as? [String:Any] else{throw LibraryProcess.Failure.badReply}
                    samples.append(sample)
                }
                let timings=try await web.callAsyncJavaScript("""
                  const timings={width:innerWidth}
                  const measure=(key,fn)=>{
                    const start=performance.now()
                    fn()
                    void by('results').offsetHeight
                    timings[key]=performance.now()-start
                  }
                  measure('list',()=>hit('[data-mode=list]'))
                  measure('grid',()=>hit('[data-mode=grid]'))
                  const search=value=>{ by('search').value=value;by('search').dispatchEvent(new Event('input')) }
                  const query=currentPage[0].name.slice(0,4)
                  measure('search',()=>search(query))
                  if(!matches.length)throw Error('search missed its own title')
                  measure('clear',()=>search(''))
                  measure('details',()=>{showDetails(currentPage[0].id);void by('detail').offsetHeight})
                  by('detail').close()
                  measure('stars',()=>activate('stars'))
                  if(matches.length!==buckets.get('stars').ids.size)throw Error('favorites count mismatch')
                  measure('all',()=>activate('all'))
                  return timings
                """,arguments:[:],in:nil,contentWorld:.page)
                guard let timing=timings as? [String:Any] else{throw LibraryProcess.Failure.badReply}
                browsing.append(timing)
                try await wait("returned to the unfiltered page","currentPage.length===100 && !photoWaiting && !polling",nil,45)
            }
            try JSONSerialization.data(withJSONObject:browsing).write(to:dir.appendingPathComponent("browsing-performance.json"))
            try JSONSerialization.data(withJSONObject:samples).write(to:dir.appendingPathComponent("favorite-performance.json"))
            guard samples.allSatisfy({ ($0["immediate"] as? Bool)==true && ($0["changed"] as? Bool)==true &&
                    ($0["sameNode"] as? Bool)==true && ($0["delta"] as? Double)==0 }) else {
                throw LibraryProcess.Failure.badReply
            }
            mark("immediate favorite state without replacing cards or moving scroll position")
            lib.shutdown();exit(0)
        }
        host.panel("diskButton")
        try await wait("native source management","by('sourcesPanel').open")
        if FileManager.default.fileExists(atPath:dir.appendingPathComponent("native-sources").path) {
            let fm=FileManager.default
            let mount=root.appendingPathComponent("test-mounts/Travel")
            let selected=mount.appendingPathComponent("Selected")
            try await wait("empty replacement view, no demo or implicit disk","moraNativeSources&&db.studio.disks.length===0&&by('scanStart').disabled&&by('firstDemo').hidden&&by('sourceExamples').hidden")
            let grant:[String:Any]=try await withCheckedThrowingContinuation { cont in
                host.request("approveSource",["authorize":true,"path":selected.path,"join":true]) { result,_ in
                    if let r=result as? [String:Any]{cont.resume(returning:r)}
                    else{cont.resume(throwing:LibraryProcess.Failure.badReply)}
                }
            }
            guard grant["slot"] as? String=="Disk001",grant["scope"] as? String=="Selected" else{throw LibraryProcess.Failure.badReply}
            lib.volumeChanged()
            try await wait("one approved directory","db.studio.disks.length===1&&db.studio.disks[0].attachedSource&&by('scanSlot').value==='Disk001'")
            try await act("by('scanFolder').value='Selected';by('allowArchive').click();hit('#scanStart')")
            try await wait("directory scan excludes unapproved neighbor","db.studio.job?.state==='complete'&&db.items.length===1&&db.studio.job.added===1&&db.items[0].places[0].relative==='Selected/Sample.mp4'")
            try await act("hit('#seeScanned');hit('.card .star')")
            try await wait("star saved to enrolled volume","buckets.get('stars').ids.size===1")
            try await wait("fixed code and Finder label","document.querySelector('[data-volume]').textContent.includes('D01') && document.querySelector('[data-volume]').title.includes('Travel')")
            try await act("""
                window.driveBtn=()=>document.querySelector('[data-volume]')
                window.driveRect=()=>{const r=driveBtn().getBoundingClientRect();return JSON.stringify([r.x,r.y,r.width,r.height,by('tree').scrollTop])}
                driveBtn().scrollIntoView({block:'center'})
                window.beforeDrive=driveRect()
                hit('#diskButton');hit('[data-pane=disks]');hit('.sourceMore summary');hit('[data-device=driveProfile]')
            """)
            try await wait("drive alias dialog opens","by('driveProfile').open && by('driveHint').textContent.includes('Travel')")
            try await act("by('driveAlias').value='影像库'")
            try await capture("drive-alias",surface:web)
            try await act("hit('#driveSave')")
            try await wait("saved drive alias","!by('driveProfile') && by('sourceRows').textContent.includes('D01 · 影像库') && by('sourceRows').textContent.includes('Travel')")
            try await act("by('sourcesPanel').close()")
            try await wait("fixed sidebar row after alias edit","beforeDrive===driveRect() && driveBtn().getAttribute('aria-current')==='page'")
            try await wait("unchanged selection after rename","by('title').textContent==='D01 · 影像库' && matches.length===1 && buckets.get('stars').ids.size===1")
            try await wait("compact card code and full hover label","document.querySelector('.card .badge').textContent==='D01' && document.querySelector('.card .badge').title.includes('影像库')")
            try await capture("drive-sidebar",surface:web)
            try await act("window.findDrive=q=>{by('search').value=q;by('search').dispatchEvent(new Event('input'))};findDrive('no-matching-volume')")
            try await wait("negative drive query","matches.length===0")
            for term in ["D01","影像库","Travel",""] {
                try await act("findDrive('\(term)')")
                try await wait("drive search \(term)","matches.length===1")
            }
            try await act("hit('.card .more');hit('#detailsTags')")
            try await wait("single-item tags from detail","by('itemTagsDialog').open && by('usedTagsArea').hidden")
            try await act("by('itemTagText').value='自然，旅行,自然';hit('#addItemTag')")
            try await wait("tag chips deduplicate","by('chosenItemTags').children.length===2")
            try await capture("single-item-tags",surface:web)
            try await act("hit('#saveItemTags')")
            try await wait("single-item tags saved","!by('itemTagsDialog')&&by('facts').textContent.includes('自然、旅行')&&db.items[0].tags.length===2")
            try await act("by('detail').close();hit('#tag');hit('#tagChoices input')")
            try await wait("custom filter retains selection","matches.length===1&&view.tags.size===1&&by('tagChoices').querySelectorAll('input').length===2")
            try await act("tagMenu(false);hit('.hit[data-play]')")
            try await verifyPlayer("enrolled source")
            try await act("hit('.hit[data-play]')")
            try await wait("second playback started","playerState==='playing'")
            let parking=root.appendingPathComponent("parked")
            try fm.moveItem(at:mount,to:parking)
            try await wait("source event stops only affected playback","!playerBusy()&&db.items.length===1&&db.items[0].places[0].status==='offline'&&buckets.get('stars').ids.size===1")
            try await act("hit('[data-drive-alias]');by('driveAlias').value='资料盘'")
            try await wait("offline alias explains local storage","by('driveHint').textContent.includes('本机')")
            try await capture("offline-alias",surface:web)
            try await act("hit('#driveSave')")
            try await wait("offline alias queued","!by('driveProfile')&&driveBtn().textContent.includes('D01 · 资料盘')&&db.studio.disks[0].aliasPending&&driveRect()===beforeDrive")
            try await act("document.querySelector('.card').dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,clientX:320,clientY:240}));hit('[data-item-action=tags]')")
            try await wait("offline item tags via context menu","by('itemTagsDialog').open&&by('chosenItemTags').children.length===2")
            try await act("hit('#emptyItemTags');by('itemTagText').value='自定义';hit('#saveItemTags')")
            try await wait("offline tags staged and obsolete filters cleared","!by('itemTagsDialog')&&view.tags.size===0&&db.items[0].tagsPending&&db.items[0].tags[0]==='自定义'")
            try fm.moveItem(at:parking,to:mount.deletingLastPathComponent().appendingPathComponent("Renamed"))
            try await wait("same disk at new mount, no autoplay","!playerBusy()&&db.items[0].places[0].status==='available'&&buckets.get('stars').ids.size===1&&db.items.length===1")
            try await wait("stable code with offline alias and tag after remount","driveBtn().title.includes('Renamed') && by('title').textContent==='D01 · 资料盘' && !db.studio.disks[0].aliasPending && !db.items[0].tagsPending && db.items[0].tags.join()==='自定义'")
            try await act("hit('.hit[data-play]')")
            try await verifyPlayer("new mount")
            try await wait("stable sidebar row after reattachment","driveRect()===beforeDrive")
            window.setContentSize(NSSize(width:720,height:604))
            try await wait("compact layout for alias edit","innerWidth<=720")
            try await act("driveBtn().scrollIntoView({block:'center'});beforeDrive=driveRect();driveBtn().dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true}))")
            try await wait("sidebar right click opens alias without changing filter","by('driveProfile').open&&by('driveAlias').value==='资料盘'&&driveBtn().getAttribute('aria-current')==='page'")
            try await act("by('driveAlias').value='长名称测试 · 旅行资料与项目影像归档';hit('#driveSave')")
            try await wait("compact alias edit keeps sidebar stable","!by('driveProfile')&&driveBtn().textContent.includes('长名称测试')&&driveRect()===beforeDrive&&driveBtn().querySelector('.num').textContent==='1'")
            try await act("hit('#diskButton');hit('[data-pane=disks]')")
            try await wait("native volume actions","!document.querySelector('[data-device=offline]')&&!!document.querySelector('[data-device=again]')")
            try await capture("native-sources",surface:web)
            try JSONSerialization.data(withJSONObject:checks).write(to:dir.appendingPathComponent("checked.json"))
            lib.shutdown();exit(0)
        }
        if seeded && FileManager.default.fileExists(atPath:dir.appendingPathComponent("checks-curated").path) {
            try await act("by('sourcesPanel').close();activate('all')")
            try await wait("two editions grouped without losing locations","db.items.length===1175 && db.items.reduce((n,r)=>n+r.places.length,0)===1223 && buckets.get('stars').ids.size===15")
            try await wait("both episode versions available with preferred HD","db.items.some(r=>r.season===5&&r.episode===2&&r.places.length===2&&r.places[0].preferred&&r.places[0].technical.width===1024)")
            try await wait("distinct titles and identifiers","db.items.filter(r=>r.name.includes('DEMO-001')).length===1 && db.items.filter(r=>r.name.includes('DEMO-002')).length===1 && db.items.filter(r=>r.name.includes('眺望山河')).length===2")
            try await act("hit('#checkDuplicates')")
            try await wait("separate copies from editions","by('dupTabs').querySelector('[data-tab=version] span')?.textContent==='0' && by('dupTabs').querySelector('[data-tab=linked] span')?.textContent==='48'")
            try await act("hit('#titleReview')")
            try await wait("translated titles not counted twice","by('translations').open && by('translationCount').textContent.includes('935') && by('translationCount').textContent.includes('793')")
            try await wait("translation questions visible","by('titleRows').children.length>0&&by('titleRows').querySelector('button[data-translation]')")
            try await act("hit('#fixedTitles');by('translationQuery').value='DEMO-001';by('translationQuery').dispatchEvent(new Event('input'))")
            try await wait("corrected title and original","by('titleRows').children.length===1&&by('titleRows').querySelector('strong').textContent.includes('DEMO-001')&&by('titleRows').querySelector('p').textContent.includes('DEMO-001')")
            window.setContentSize(NSSize(width:720,height:604))
            try await wait("compact translation review fits","innerWidth<=720&&by('translations').getBoundingClientRect().right<=innerWidth&&by('titleRows').scrollWidth<=by('titleRows').clientWidth")
            try await act("hit('#titleRows button[data-translation]')")
            try await wait("open correct title details","by('detail').open && by('mediaTitle').textContent.includes('DEMO-001')")
            try await act("by('detail').close();by('translations').close();hit('#dupTabs [data-tab=linked]');by('dupSearch').value='眺望山河';by('dupSearch').dispatchEvent(new Event('input'))")
            try await wait("two encodings listed separately","by('dupList').querySelectorAll('.dupEntry').length===2&&by('dupList').textContent.includes('2 个版本')")
            try await act("hit('#dupList [data-do=undo]');hit('#askYes')")
            try await wait("reversible edition split preserves both files","db.items.length===1176 && by('dupMessage').textContent.includes('撤销关联')",nil,25)
            try JSONSerialization.data(withJSONObject:checks).write(to:dir.appendingPathComponent("checked.json"))
            lib.shutdown();exit(0)
        }
        if seeded && FileManager.default.fileExists(atPath:dir.appendingPathComponent("checks-linked").path) {
            try await act("by('sourcesPanel').close();activate('all')")
            try await wait("verified import collapses 46 copies without dropping positions","db.items.length===1177&&buckets.get('copies').ids.size===46&&db.items.reduce((s,r)=>s+r.places.length,0)===1223")
            try await act("by('search').value='DEMO-003';by('search').dispatchEvent(new Event('input'));hit('#checkDuplicates')")
            try await wait("DEMO-003 one card, one favorite, two positions","matches.length===1&&matches[0].favorite&&matches[0].places.length===2&&by('duplicates').open&&by('dupTabs').querySelector('[data-tab=linked] span')?.textContent==='46'")
            try await act("hit('#dupTabs [data-tab=linked]');by('dupSearch').value='DEMO-003';by('dupSearch').dispatchEvent(new Event('input'))")
            try await wait("one group available to split","by('dupList').querySelectorAll('.dupCard').length===1&&by('dupList').querySelectorAll('.dupEntry').length===2&&!!document.querySelector('[data-do=undo]')")
            try await act("hit('#dupList [data-do=undo]');hit('#askYes')")
            try await wait("split restores both positions and stars","db.items.length===1223-45&&matches.length===2&&matches.every(r=>r.favorite)&&by('dupMessage').textContent.includes('撤销关联')",nil,30)
            try await act("hit('#dupTabs [data-tab=exact]');hit('#dupList [data-do=merge]');hit('#askYes')")
            try await wait("relink after manual split","matches.length===1&&matches[0].favorite&&db.items.length===1177&&by('dupMessage').textContent.includes('关联位置')",nil,30)
            try await act("hit('#dupTabs [data-tab=version]');by('dupSearch').value='样片';by('dupSearch').dispatchEvent(new Event('input'))")
            try await wait("same title is advisory only","by('dupList').querySelectorAll('.dupEntry').length===2&&!by('dupList').querySelector('[data-do=merge]')")
            try await act("hit('#dupList [data-do=ignore]');hit('#askYes')")
            try await wait("keep separate","by('dupTabs').querySelector('[data-tab=ignored] span').textContent==='1'&&by('dupMessage').textContent.includes('保持独立')")
            try await act("hit('#dupTabs [data-tab=ignored]');hit('#dupList [data-do=restore]');hit('#askYes')")
            try await wait("restore review without merging","by('dupTabs').querySelector('[data-tab=ignored] span').textContent==='0'&&by('dupMessage').textContent.includes('恢复检查')")
            window.setContentSize(NSSize(width:720,height:604))
            try await act("hit('#dupTabs [data-tab=linked]');by('dupSearch').value='';by('dupSearch').dispatchEvent(new Event('input'))")
            try await wait("compact duplicate review fits","innerWidth<=720&&by('duplicates').getBoundingClientRect().right<=innerWidth&&by('dupList').scrollWidth<=by('dupList').clientWidth&&by('dupList').querySelectorAll('.dupCard').length===46")
            try await act("by('duplicates').close();hit('#diskButton');hit('#rebuildIndex');hit('#askYes')")
            try await wait("linked locations survive index rebuild","db.items.length===1177&&matches.length===1&&matches[0].places.length===2&&matches[0].favorite&&db.studio.recovery.progress===0&&by('toast').textContent.includes('重建')",nil,40)
            try JSONSerialization.data(withJSONObject:checks).write(to:dir.appendingPathComponent("checked.json"))
            lib.shutdown();exit(0)
        }
        if seeded{
            try await act("hit('[data-pane=manage]')")
            let choices: [[String:Any]]=try await withCheckedThrowingContinuation { cont in
                host.request("seriesChoices",[:]) { value,error in
                    guard let entries=value as? [[String:Any]], error==nil else {
                        cont.resume(throwing:LibraryProcess.Failure.badReply);return
                    }
                    cont.resume(returning:entries)
                }
            }
            guard Set(choices.compactMap{$0["series_uuid"] as? String}).count==15,
                  choices.allSatisfy({($0["title"] as? String)?.isEmpty==false}) else {throw LibraryProcess.Failure.badReply}
            mark("Fetch lists 15 distinct V2 series from the offline library")
            try await wait("0.6.0 snapshot from offline input","db.items.length===1223&&db.engine.source.records===1223&&db.engine.source.drafts===3&&db.studio.recovery.fullCovers===1012&&buckets.get('stars').ids.size===18&&buckets.get('past').ids.size===40&&db.external.count===0&&db.external.local.count===0",nil,32)
            try await act("""
                activate('all')
                window.sizes=()=>[...by('resolutionMenu').querySelectorAll('[data-size]')].map(b=>[b.dataset.size,Number(b.querySelector('.total').textContent.replaceAll(',',''))])
                window.qualityCounts=Object.fromEntries(sizes())
                window.changeSize=key=>{
                  by('resolution').click()
                  const option=by('size-'+(key||'any'))
                  if(option.closest('[hidden]'))hit('#toggle-'+FrameQuality.parent(key))
                  option.click()
                }
                window.topCount=()=>sizes().filter(([k])=>k&&FrameQuality.parent(k)===k).reduce((n,o)=>n+o[1],0)
                window.matchesMenu=sizes().every(([key,count])=>{changeSize(key);return count===matches.length})
                changeSize('')
                expandFormats('1080',false)
            """)
            try await wait("tier and format counts match all 1223 results","matchesMenu&&qualityCounts['']===1223&&qualityCounts['1080']===549&&qualityCounts['1080-standard']===544&&qualityCounts['1080-wide']===5&&qualityCounts['720']===367&&qualityCounts['720x1280']===6&&qualityCounts['720x960']===1&&qualityCounts['1080x1506']===1&&qualityCounts['portrait-other']===3&&qualityCounts.unknown===12&&qualityCounts.other===284&&topCount()===1223")
            try await wait("compact tier order and portrait labels","sizes().map(o=>o[0]).join(',')===',1080,1080-standard,1080-wide,720,1080x1506,720x1280,720x960,portrait-other,other,unknown'&&by('resolutionMenu').querySelectorAll('.portrait').length===4&&by('resolutionLabel').textContent==='全部清晰度'")
            log("FILTERS "+((try? await web.evaluateJavaScript("JSON.stringify(qualityCounts)") as? String) ?? ""))
            try await act("by('sourcesPanel').close();by('results').hidden=true;hit('#resolution');window.pickerTop=by('resolution').getBoundingClientRect().top;hit('#toggle-1080')")
            try await wait("disclosure leaves results, trigger and menu in place","!by('resolutionMenu').hidden&&!by('formats-1080').hidden&&view.resolution===''&&matches.length===1223&&by('resolution').getBoundingClientRect().top===pickerTop")
            try await wait("all choices fit in a single column","by('resolutionMenu').scrollHeight===by('resolutionMenu').clientHeight&&new Set([...document.querySelectorAll('#resolutionMenu .total')].map(n=>n.getBoundingClientRect().right)).size===1")
            // Capture just the opaque menu with artwork and titles hidden in this test view.
            guard let bounds=try await web.evaluateJavaScript("(()=>{const b=by('resolutionMenu').getBoundingClientRect();return [b.x,b.y,b.width,b.height]})()") as? [Double],
                  bounds.count==4,bounds[2]<=250,bounds[3]<=460 else{throw LibraryProcess.Failure.badReply}
            let config=WKSnapshotConfiguration()
            config.rect=CGRect(x:bounds[0],y:bounds[1],width:bounds[2],height:bounds[3])
            let menuImage=try await web.takeSnapshot(configuration:config)
            guard let tiff=menuImage.tiffRepresentation,let png=NSBitmapImageRep(data:tiff)?.representation(using:.png,properties:[:]) else{throw LibraryProcess.Failure.badReply}
            try png.write(to:dir.appendingPathComponent("resolution-counts.png"))
            window.setContentSize(NSSize(width:720,height:604))
            try await Task.sleep(nanoseconds:500_000_000)
            let menuSizes=try await web.evaluateJavaScript("JSON.stringify([innerWidth,innerHeight,by('resolutionMenu').getBoundingClientRect().bottom,by('resolutionMenu').scrollHeight,by('resolutionMenu').clientHeight,by('chooseRows').getBoundingClientRect().right])")
            log("MENU "+String(describing:menuSizes))
            try await wait("compact resolution menu is within the window","innerWidth<=720&&by('resolutionMenu').getBoundingClientRect().bottom<=innerHeight&&by('resolutionMenu').scrollHeight===by('resolutionMenu').clientHeight&&by('chooseRows').getBoundingClientRect().right<=innerWidth")
            try await act("hit('#size-1080-wide')")
            try await wait("widescreen choice keeps exact dimensions in details","view.resolution==='1080-wide'&&matches.length===5&&matches.every(r=>{const t=firstPlace(r).technical;const d=facts(r);return d.includes('宽银幕')&&d.includes('实际分辨率')&&d.includes(t.width+' × '+t.height)})")
            try await act("changeSize('1080-standard')")
            try await wait("standard framing excludes widescreen","matches.length===544&&matches.every(r=>qualityOf(r,firstPlace(r))==='1080-standard')")
            try await act("changeSize('1080')")
            try await wait("whole tier includes both formats","matches.length===549&&by('resolutionLabel').textContent==='1080p'")
            try await act("changeSize('720x1280')")
            try await wait("portrait remains a separate filter","matches.length===6&&by('resolutionLabel').textContent.includes('竖屏')&&facts(matches[0]).includes('720 × 1280')")
            window.setContentSize(NSSize(width:1180,height:778))
            try await act("""
                setResolutionMenu(false);by('results').hidden=false;activate('all')
                window.serialSearch=key=>{by('search').value=key;by('search').dispatchEvent(new Event('input'))}
                serialSearch(' x-000001 ')
            """)
            try await wait("internal ID search in grid","matches.length===1&&matches[0].serials.includes('X-000001')&&currentPage.length===1")
            try await act("hit('.hit[data-detail]')")
            try await wait("V2 internal ID appears as selectable detail","by('detail').open&&[...by('facts').querySelectorAll('dt')].some(t=>t.textContent==='片库编号'&&t.nextElementSibling.textContent==='X-000001'&&getComputedStyle(t.nextElementSibling).webkitUserSelect==='text')")
            try await act("by('detail').close();hit('[data-mode=list]');serialSearch('X000002')")
            try await wait("internal ID search in list without hyphen","matches.length===1&&matches[0].serials.includes('X-000002')&&view.page===1&&facts(matches[0]).includes('X-000002')")
            try await act("serialSearch('X-000002');hit('[data-mode=grid]')")
            try await wait("full ID and compact forms find the same title","matches.length===1&&matches[0].serials.includes('X-000002')")
            try await act("serialSearch('');activate('stars')")
            try await wait("counts follow favorites, not just the current page","sizes()[0][1]===18&&topCount()===18")
            try await act("activate('all');hit('#diskButton');hit('[data-pane=manage]')")
            try await act("hit('#recoverLibrary');hit('#tryRecovery')")
            try await wait("new Mac from cloned volume manifests","by('restoreResult').textContent.includes('1223')&&by('restoreResult').textContent.includes('1012')",nil,55)
            try await act("by('recoverBox').close();by('sourcesPanel').close();activate('stars')")
            try await wait("18 stars, history cannot play","matches.length===18&&!document.querySelector('.hit[data-play]')&&!!document.querySelector('.art img:not([hidden])')",nil,30)
            let classic=try await switchClassic()
            try await wait("classic view shares V2","db.assets.length===1223&&db.assets.filter(x=>x.is_favorite).length===18&&db.assets.every(x=>x.status==='offline')",classic,30)
            try await act("""
                window.classicSerialSearch=key=>{el('search').value=key;el('search').dispatchEvent(new Event('input'))}
                classicSerialSearch('x-000002')
            """,classic)
            try await wait("classic search by archive serial","mediaRows(null).length===1 && librarySerials(mediaRows(null)[0])[0]==='X-000002'",classic)
            try await act("void showMediaDetails(mediaRows(null)[0].asset_uuid)",classic)
            try await wait("classic details include the serial","el('mediaDetails').open && el('mediaDetailsFields').textContent.includes('X-000002')",classic)
            try await act("el('mediaDetails').close();classicSerialSearch('X000001')",classic)
            try await wait("classic compact ID","mediaRows(null).length===1&&librarySerials(mediaRows(null)[0])[0]==='X-000001'",classic)
            try await act("classicSerialSearch('')",classic)
            host.choose("v2")
            try await wait("retained selection","matches.length===18")
            try await act("hit('.hit');hit('#detailsGroup');by('gTitle').value='版本切换检查';hit('#gSave')")
            try await wait("write V2 category","db.studio.groups.some(g=>g.name==='版本切换检查')",nil,30)
            try await act("by('groupsBox').close();by('detail').close();activate('availableNow')")
            try await wait("explicit fixture entry","!matches.length&&!!by('scanSamplesHere')")
            try await act("hit('#scanSamplesHere')")
            try await wait("1223 originals plus five explicitly scanned fixtures","db.items.length===1228&&matches.length===5&&db.studio.job.state==='complete'",nil,65)
            try await act("by('sourcesPanel').close();hit('.hit[data-play]')")
            try await verifyPlayer("play after migration")
            // Only manipulate files generated by demoSeed under this QA process's private root.
            try await act("""
              const r=matches.find(r=>r.places.some(p=>p.slot==='Travel'&&p.relative.includes('潮汐之间')))
              window.movieID=r.id;window.initialPlace=r.places[0].id;window.initialVersion=r.places[0].version
              window.testGroup=db.studio.groups.find(g=>g.name==='版本切换检查').id
              document.querySelector('[data-star="'+movieID+'"]').click()
              """)
            try await wait("star on V2 only","buckets.get('stars').ids.size===19",nil,30)
            try await act("""
              window.rpcSteps=async tasks=>{
                window.doneSteps=false
                for(const [method,params] of tasks){
                  let reply=await rpc(method,params)
                  while(method==='scan'&&reply.state==='running')reply=await rpc('step')
                  if(method==='scan'&&reply.state!=='complete')throw Error('incomplete')
                }
                apply(await rpc('snapshot'));window.doneSteps=true
              }
              rpcSteps([['edit',{id:movieID,title:'迁移样片',work:'旅行',tags:'自然',web:''}],
                      ['membership',{group:testGroup,id:movieID,order:2,selected:true}]])
            """)
            try await wait("persistent hand edits","doneSteps&&items.get(movieID).membership?.[testGroup]===2",nil,20)
            let source=root.appendingPathComponent("volumes/Travel/样片/潮汐之间 S01E01.mp4")
            let moved=root.appendingPathComponent("volumes/Travel/样片/新目录/海岸.mp4")
            let across=root.appendingPathComponent("volumes/Archive/海岸.mp4")
            try FileManager.default.createDirectory(at:moved.deletingLastPathComponent(),withIntermediateDirectories:true)
            try FileManager.default.moveItem(at:source,to:moved)
            try await act("rpcSteps([['scan',{slot:'Travel',scope:'样片',authorize:true}]])")
            try await wait("rename and folder change keep location","doneSteps&&db.studio.job.moved===1&&items.get(movieID).places[0].id===initialPlace&&items.get(movieID).places[0].relative==='样片/新目录/海岸.mp4'",nil,24)
            try await act("document.querySelector('[data-play=\"'+movieID+'\"]').click()")
            try await verifyPlayer("renamed file")
            try await act("""
              activate('all')
              window.geo=()=>['search','privacy','refresh','resolution','tag','layout','chooseRows','page','size'].flatMap(k=>{
                const r=by(k).getBoundingClientRect();return [r.x,r.y,r.width,r.height]
              })
            """)
            for width in [720,1130]{
                window.setContentSize(NSSize(width:width,height:width==720 ? 604:778))
                try await Task.sleep(nanoseconds:400_000_000)
                for action in ["offline","connect"]{
                    try await act("""
                      by('scroll').scrollTop=95;by('search').focus({preventScroll:true})
                      window.beforeTop=by('scroll').scrollTop;window.previousAnchor=selectedAnchor();window.boxes=JSON.stringify(geo())
                      window.elapsedMS=null;const start=performance.now()
                      rpc('device',{slot:'Travel',action:'\(action)'}).then(data=>{
                        apply(data)
                        // Force layout before measuring. A fully hidden window may never get a display refresh callback.
                        by('results').getBoundingClientRect()
                        window.elapsedMS=performance.now()-start
                      })
                    """)
                    try await wait("geometry and focus \(width) \(action)","elapsedMS!==null&&beforeTop>0&&beforeTop===by('scroll').scrollTop&&JSON.stringify(geo())===boxes&&document.activeElement===by('search')&&selectedAnchor()?.id===previousAnchor.id&&selectedAnchor()?.y===previousAnchor.y&&db.items.length===1228&&buckets.get('stars').ids.size===19&&buckets.get('availableNow').ids.size===\(action=="offline" ? 2:5)")
                    guard let ms=try await web.evaluateJavaScript("Math.round(elapsedMS)") as? Int,ms<=3000 else{throw LibraryProcess.Failure.badReply}
                    log("LATENCY \(width) \(action) \(ms)")
                }
            }
            try FileManager.default.moveItem(at:moved,to:across)
            try await act("rpcSteps([['device',{slot:'Travel',action:'offline'}],['scan',{slot:'Archive',scope:'',authorize:true,join:true}]])")
            try await wait("cross-volume review required","doneSteps&&db.items.length===1229&&db.items.some(r=>r.related?.some(x=>x.item===movieID))",nil,25)
            try await act("""
              const r=db.items.find(r=>r.related?.some(x=>x.item===movieID))
              rpcSteps([['link',{id:r.id,source:movieID,version:initialVersion}]])
            """)
            try await wait("confirmed association preserves version and decisions","doneSteps&&db.items.length===1228&&items.get(movieID).places.length===2&&items.get(movieID).places.every(p=>p.version===initialVersion)&&items.get(movieID).favorite&&items.get(movieID).membership?.[testGroup]===2&&items.get(movieID).name==='迁移样片'&&items.get(movieID).sources.some(o=>o.platform==='x')",nil,22)
            try await act("activate('availableNow');document.querySelector('[data-play=\"'+movieID+'\"]').click()")
            try await verifyPlayer("after confirmed cross-volume move")
            try await act("rpcSteps([['device',{slot:'Travel',action:'connect'}]])")
            try await wait("original volume returns without duplication","doneSteps&&db.items.length===1228&&items.get(movieID).places.length===2&&items.get(movieID).places.some(p=>p.status==='missing')",nil,20)
            stage="archive version switch"
            let first:Bool=await withCheckedContinuation{cont in host.switchArchive{cont.resume(returning:$0)}}
            guard first,model.archiveStatus.frozen else{throw LibraryProcess.Failure.badReply}
            var frozen:WKWebView?
            for _ in 0..<48{
                if let c=host.classic,c.window === window,c !== classic {frozen=c;break}
                try await Task.sleep(nanoseconds:160_000_000)
            }
            guard let frozen else{throw LibraryProcess.Failure.badReply}
            try await wait("frozen view reads its own data","window.moraFrozen&&db.assets.length===1223&&db.assets.filter(x=>x.is_favorite).length===18&&document.querySelectorAll('.media-open[data-action=play]').length===0",frozen,30)
            let blocked:Bool=await withCheckedContinuation{c in
                host.request("favorite",["id":"blocked","selected":true]){_,error in c.resume(returning:error != nil)}
            }
            guard blocked else{throw LibraryProcess.Failure.badReply}
            mark("rollback blocks writes")
            let next:Bool=await withCheckedContinuation{c in host.switchArchive{c.resume(returning:$0)}}
            guard next,!model.archiveStatus.frozen else{throw LibraryProcess.Failure.badReply}
            try await wait("V2 edits restored","db?.items.length===1228&&db.studio.groups.some(g=>g.name==='版本切换检查')&&buckets.get('stars').ids.size===19",nil,32)
            try await act("by('diskButton').click();document.querySelector('[data-pane=manage]').click();by('rebuildIndex').click();by('askYes').click()")
            try await wait("rebuild preserves catalog and choices","db.items.length===1228&&db.studio.groups.some(g=>g.name==='版本切换检查')&&buckets.get('stars').ids.size===19&&db.studio.recovery.fullCovers===1017&&db.studio.recovery.progress===0",nil,55)
        }else{
            try await wait("one source panel with explicit scope","!!by('addSource')&&by('scanStart').disabled&&by('sourceTabs').children.length===3&&by('picker').offsetWidth>0")
            try await act("by('sourcesPanel').close();hit('#addSource')")
            try await wait("sidebar opens scan in place","by('sourcesPanel').open&&by('scanStart').offsetWidth>0")
            try await act("hit('#demoSeed')")
            try await wait("scan","db.items.length===5&&db.studio.job?.state==='complete'",nil,30)
            try await act("hit('#demoFetch')")
            try await wait("X and YouTube sample sources","db.items.length===6&&buckets.get('x').ids.size===1&&buckets.get('youtube').ids.size===1")
            try await act("hit('[data-pane=disks]')")
            try await wait("source rows show library counts","by('sourceRows').querySelectorAll('[data-device=browse]').length===2")
            try await capture("devices",surface:web)
            try await act("hit('[data-device=browse][data-slot=Travel]')")
            try await wait("disk to filtered media","!by('sourcesPanel').open&&matches.length===3&&!!view.disk")
            try await act("hit('#addSource');hit('[data-pane=disks]');hit('[data-device=again][data-slot=Local]')")
            try await wait("rescan reuses metadata","db.studio.job?.state==='complete'&&db.studio.job?.slot==='Local'&&db.studio.job?.unchanged===2&&db.items.length===6",nil,20)
            try await act("hit('#seeScanned')")
            try await wait("scan result to same browser","!by('sourcesPanel').open&&matches.length===3")
            try await act("by('sourcesPanel').close();activate('availableNow');hit('.card .star')")
            try await wait("V2 favorite","buckets.get('stars').ids.size===1")
            model.setCoverBlurEnabled(false)
            try await wait("settings and visible thumbnails","!document.body.classList.contains('protected')&&document.querySelectorAll('.card img:not([hidden])').length===6")
            try await act("by('toast').hidden=true")
            try await capture("library",surface:web)
            try await act("""
                window.firstTwo=db.items.slice(0,2).map(x=>x.id)
                window.beforeTags=db.items.map(r=>r.tags)
                window.beforeTech=db.items.map(r=>r.places.map(p=>p.technical))
                db.items.forEach((r,i)=>{
                   r.tags=[['旅行'],['自然'],['自然','旅行'],['城市'],['城市'],['风光']][i]
                   r.places.forEach(p=>p.technical={width:[1080,1920,1920,1024,3840,400][i],height:[1920,1080,1128,720,2160,299][i]})
                })
                rebuild();render(true)
                window.chooseTag=t=>[...by('tagChoices').querySelectorAll('input')].find(b=>b.value===t).click()
                by('tag').click();chooseTag('旅行');chooseTag('自然')
            """)
            try await wait("tag union, no duplicate or disk selector","!by('disk')&&matches.length===3&&view.tags.size===2&&!by('tagMenu').hidden")
            try await capture("filters",surface:web)
            try await act("tagMenu(false);hit('#resolution');hit('#size-1080')")
            try await wait("multi-tag context, portrait, exact unusual HD and 720 cutoff","matches.length===1&&matches[0].id===firstTwo[1]&&by('size-any').querySelector('.total').textContent==='3'&&by('size-1080x1920').querySelector('.portrait')?.textContent==='竖屏'&&by('size-1920x1128')&&qualityOf({})==='unknown'&&qualityOf({width:1920,height:719})==='other'&&qualityOf({width:721,height:1280})==='721x1280'")
            try await act("by('tag').click();hit('#clearTags');tagMenu(false);hit('#resolution')")
            try await wait("menu selection and count alignment","by('resolution').getAttribute('aria-expanded')==='true'&&by('size-1080').getAttribute('aria-checked')==='true'&&by('size-720').querySelector('.total').textContent==='1'&&new Set([...by('resolutionMenu').querySelectorAll('.total')].map(n=>n.getBoundingClientRect().right)).size===1")
            try await capture("resolution",surface:web)
            try await act("""
                by('size-1080').dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true}))
                window.nextSize=document.activeElement.id
                document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}))
            """)
            try await wait("keyboard moves and dismisses without changing selection","nextSize==='size-720'&&by('resolutionMenu').hidden&&view.resolution==='1080'&&document.activeElement===by('resolution')")
            try await act("""
                hit('#resolution');hit('#size-any')
                const row=db.items[1]
                row.places.push({...row.places[0],id:'test-copy'})
                row.places.push({...row.places[0],id:'test-wide',technical:{width:1920,height:800}})
                by('search').value=row.name;by('search').dispatchEvent(new Event('input'))
            """)
            try await wait("search narrows counts and duplicate locations count once","matches.length===1&&by('size-1080').querySelector('.total').textContent==='1'&&by('size-any').querySelector('.total').textContent==='1'")
            try await act("""
                const row=db.items[1]
                StudioUI.details(row)
                by('useLocation').value=row.places[0].id
                by('useLocation').dispatchEvent(new Event('change'))
                hit('#resolution')
                by('size-1080').dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowRight',bubbles:true}))
            """)
            try await wait("keyboard opens format choices without selecting","!by('formats-1080').hidden&&document.activeElement.id==='size-1080-standard'&&view.resolution===''&&by('size-1080-standard').querySelector('.total').textContent==='1'&&by('size-1080-wide').querySelector('.total').textContent==='1'")
            try await act("hit('#size-1080-wide')")
            try await act("StudioUI.details(db.items[1])")
            try await wait("previous choice cannot override selected format","matches.length===1&&firstPlace(matches[0]).id==='test-wide'&&facts(matches[0]).includes('1920 × 800')&&by('useLocation').selectedIndex===0&&by('useLocation').options[1].disabled")
            try await act("""
                const row=db.items[1],wide=row.places.at(-1)
                window.oldStatus=wide.status
                wide.status='available'
                window.matchedPlayback=StudioUI.place(row)?.id
                wide.status=oldStatus
            """)
            try await wait("eligible playback version survives a change of format","matchedPlayback==='test-wide'")
            try await act("hit('#resolution');by('size-1080-wide').dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowLeft',bubbles:true}))")
            try await wait("keyboard closes disclosure without clearing filter","by('formats-1080').hidden&&document.activeElement.id==='size-1080'&&view.resolution==='1080-wide'")
            try await act("hit('#size-any');by('useLocation').value='';by('useLocation').dispatchEvent(new Event('change'));db.items[1].places.splice(-2);by('search').value='';by('search').dispatchEvent(new Event('input'));hit('#resolution');hit('#size-other')")
            try await wait("clear tags and select other","view.tags.size===0&&matches.length===1&&matches[0].id===db.items[5].id")
            try await act("db.items.forEach((r,i)=>{r.tags=beforeTags[i];r.places.forEach((p,k)=>p.technical=beforeTech[i][k])});rebuild();activate('availableNow')")
            for width in [720,1180] {
                window.setContentSize(NSSize(width:width,height:width==720 ? 604:778))
                try await Task.sleep(nanoseconds:430_000_000)
                try await act("""
                  window.rectangles=()=>['search','privacy','refresh','resolution','tag','layout','chooseRows','page','size'].flatMap(k=>{
                     const r=by(k).getBoundingClientRect();return [r.x,r.y,r.width,r.height]})
                  window.before=JSON.stringify(rectangles())
                  window.testDisk=action=>rpc('device',{slot:'Travel',action}).then(s=>{apply(s);window.diskDone=action})
                  testDisk('offline')
                """)
                try await wait("simulated disconnect \(width)","diskDone==='offline'&&matches.length===3&&db.items.length===6&&buckets.get('stars').ids.size===1&&JSON.stringify(rectangles())===before")
                try await act("testDisk('connect')")
                try await wait("simulated reconnect \(width)","diskDone==='connect'&&matches.length===6&&buckets.get('stars').ids.size===1&&JSON.stringify(rectangles())===before")
                if width==720 {try await capture("compact",surface:web)}
            }
            try await act("activate('x');window.kept=matches[0].id;by('search').value=matches[0].name.slice(0,2);by('search').dispatchEvent(new Event('input'))")
            let classic=try await switchClassic()
            try await wait("same favorite in classic","db.assets.length===6&&db.assets.filter(x=>x.is_favorite).length===1&&document.querySelector('.media-favorite[aria-pressed=true]')",classic)
            try await capture("classic",surface:classic)
            try await act("document.querySelector('.media-favorite[aria-pressed=true]').click()",classic)
            try await wait("classic change visible in V2","buckets.get('stars').ids.size===0")
            try await act("document.querySelector('.media-open[data-action=play]').click()",classic)
            try await verifyPlayer("from classic")
            let fixtureURL=root.appendingPathComponent("drive/fixtures/qa1.mp4")
            try FileManager.default.createDirectory(at:fixtureURL.deletingLastPathComponent(),withIntermediateDirectories:true)
            try FileManager.default.copyItem(at:Bundle.main.resourceURL!.appendingPathComponent("Samples/1.bin"),to:fixtureURL)
            host.choose("drive")
            try await wait("Drive preview","cloud.folder?.items.length===6&&document.querySelectorAll('.cloud-card').length===6",classic)
            try await act("document.querySelector('[data-action=cloud-layout]').click()",classic)
            try await wait("Drive list posters","document.querySelectorAll('.cloud-row .media-poster').length===6",classic)
            try await capture("drive",surface:classic)
            try await wait("Drive native catalog and fixture identity","cloud.status.email==='qa@example.invalid'&&cloud.folder.items.every(v=>v.id.startsWith('qa'))",classic)
            try await act("document.querySelector('.cloud-row[data-id=qa1]').click()",classic)
            try await verifyPlayer("Drive local playback")
            host.choose("v2")
            try await wait("source and search retained","by('search').value.length===2&&matches.length===1&&matches[0].id===kept")
            try await act("""
                showDetails(kept)
                const s=getSelection(),link=by('facts').querySelector('[data-page-url]')
                const copied=[by('mediaTitle'),by('locations').querySelector('small'),link].every(n=>{
                  if(!n||getComputedStyle(n).webkitUserSelect!=='text')return false
                  const range=document.createRange();range.selectNodeContents(n);s.removeAllRanges();s.addRange(range)
                  return s.toString()===n.textContent&&s.toString().length>0
                })
                window.okCopy=copied
                link.dispatchEvent(new MouseEvent('click',{bubbles:true,detail:1}))
            """)
            try await wait("selectable title, path and source","okCopy")
            try await Task.sleep(nanoseconds:200_000_000)
            guard lib.verifiedLinks.isEmpty else{throw LibraryProcess.Failure.badReply}
            try await act("getSelection().removeAllRanges();by('facts').querySelector('[data-page-url]').dispatchEvent(new MouseEvent('click',{bubbles:true,detail:1}))")
            try await Task.sleep(nanoseconds:200_000_000)
            guard lib.verifiedLinks.count==1 else{throw LibraryProcess.Failure.badReply}
            mark("only a single click opens the URL, intercepted in QA")
            try await act("by('detail').close();by('search').value='';by('search').dispatchEvent(new Event('input'));activate('availableNow')")
            host.panel("diskButton")
            try await wait("sources reopen","by('sourcesPanel').open")
            try await capture("sources",surface:web)
            try await act("by('sourcesPanel').close()")
            host.panel("aiButton")
            try await wait("AI panel","by('analysisBox').open")
            try await act("by('analysisBox').close()")
            app.showSettings(.library)
            guard let settings=NSApp.windows.first(where:{$0.identifier?.rawValue=="MoraSettings"}),settings.alphaValue==0 else{throw LibraryProcess.Failure.badReply}
            settings.orderOut(nil);mark("native settings")
            try await act("hit('.hit[data-play]')")
            try await verifyPlayer("from library")
            stage="local share"
            let status=try await FrameCommand.request("start")
            guard let addr=status["url"] as? String,let link=URL(string:addr),link.host=="127.0.0.1" else{throw LibraryProcess.Failure.badReply}
            let session=URLSession(configuration:.ephemeral)
            let (page,_)=try await session.data(from:link)
            let body=String(decoding:page,as:UTF8.self)
            guard let media=body.range(of:"media/[a-f0-9]{64}",options:.regularExpression),
                  !body.contains(root.path),!body.contains("https://") else{throw LibraryProcess.Failure.badReply}
            var request=URLRequest(url:link.appendingPathComponent(String(body[media])))
            request.setValue("bytes=0-63",forHTTPHeaderField:"Range")
            let (chunk,response)=try await session.data(for:request)
            guard (response as? HTTPURLResponse)?.statusCode==206, chunk.count==64 else{throw LibraryProcess.Failure.badReply}
            let closed=try await FrameCommand.request("stop")
            guard closed["running"] as? Bool==false,(try? await session.data(for:request))==nil else{throw LibraryProcess.Failure.badReply}
            mark("V2 private loopback page, 206 range, revoked on stop")
            stage="Fetch HTTP"
            model.downloadQueueVisible=true
            let port=ProcessInfo.processInfo.environment["QA_PORT"] ?? ""
            guard Int(port) != nil else {throw LibraryProcess.Failure.badReply}
            model.link="http://127.0.0.1:\(port)/sample.mp4"
            model.addLink()
            for _ in 0..<60{
                try await Task.sleep(nanoseconds:550_000_000)
                if !model.isBusy,model.tasks.contains(where:{$0.frameArchive?.status=="archived"}){break}
                if model.error != nil || model.tasks.first?.frameArchive?.status=="error"{break}
                model.refresh()
            }
            guard let task=model.tasks.first(where:{$0.isFinished&&$0.frameArchive?.status=="archived"}) else{throw LibraryProcess.Failure.badReply}
            mark("native HTTP download and archive")
            try await capture("fetch")
            model.reveal(task,play:true)
            try await verifyPlayer("from Fetch")
            model.downloadQueueVisible=false
            try await wait("download visible on return","db.items.some(i=>i.places.some(p=>p.relative==='Fetch/sample.mp4'))")
            try await act("showDetails(kept);hit('#detailsAI');by('provider').value='mlx';by('provider').onchange();hit('#enableAI')")
            try await wait("offline Qwen model","db.studio.ai.provider==='mlx'&&db.studio.ai.enabled",nil,62)
            try await act("by('aiLevel').value='2';hit('#aiPreview')")
            try await wait("text-only request","!by('aiStart').hidden&&by('aiLevel').options[2].disabled")
            try await act("hit('#aiStart')")
            try await wait("offline suggestion on fixture","db.studio.analysis?.state==='complete'&&items.get(kept).analysis?.provider==='mlx'",nil,84)
            try await capture("ai",surface:web)
            try await act("hit('#disableAI')")
            try await wait("revoke AI","!db.studio.ai.enabled")
            try await act("by('provider').value='local';by('provider').onchange();by('model').value='test-local';by('endpoint').value='http://127.0.0.1:\(port)/v1';by('budget').value='1';by('aiLevel').value='1';hit('#enableAI');hit('#askYes')")
            try await wait("OpenAI compatible loopback capability probe","db.studio.ai.enabled&&db.studio.ai.provider==='local'&&!db.studio.ai.vision")
            try await act("hit('#aiPreview')")
            try await wait("L1 minimal data preview","!by('aiStart').hidden&&!by('aiEvidence').querySelector('img')")
            try await act("hit('#aiStart')")
            try await wait("loopback provider response stored for review","db.studio.analysis.state==='complete'&&items.get(kept).analysis?.proposal?.title==='候选片名'&&db.studio.ai.used===1")
            try await act("hit('#disableAI')")
            try await wait("revoke loopback provider","!db.studio.ai.enabled")
        }
        try JSONSerialization.data(withJSONObject:checks).write(to:dir.appendingPathComponent("checked.json"))
        lib.shutdown();exit(0)
    }catch{
        log("FAIL "+stage)
        if seeded,let info=try? await web.evaluateJavaScript("JSON.stringify([window.elapsedMS,window.beforeTop,by('scroll')?.scrollTop,window.previousAnchor?.y,selectedAnchor()?.y,window.previousAnchor?.id===selectedAnchor()?.id,document.activeElement===by('search'),window.boxes===JSON.stringify(window.geo?.()),buckets.get('availableNow')?.ids.size,db?.items?.length,db?.studio?.job?.state])"){log(String(describing:info))}
        if !seeded{
            if let info=try? await web.evaluateJavaScript("JSON.stringify([db?.items.length,document.querySelector('#toast')?.textContent,playerState])"){log(String(describing:info))}
            if let info=try? await host.classic?.evaluateJavaScript("JSON.stringify([tab,db?.assets?.length,cloud?.folder?.items?.length,cloud?.error,document.querySelector('#error')?.textContent])"){log(String(describing:info))}
            log(String(describing:error).prefix(360).description)
            log("Fetch "+String(model.error?.prefix(180) ?? "")+" "+String(describing:model.tasks.first?.frameArchive?.status))
        }
        lib.shutdown();exit(1)
    }
}
#endif
