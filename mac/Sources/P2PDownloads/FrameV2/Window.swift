import AppKit
import WebKit

@MainActor
final class LibraryWindow: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    let web: FrameWebView
    var window:NSWindow? { web.window }
    var showFetch:(()->Void)?
    var settings:((String)->Void)?
    var privacy:((Bool)->Void)?
    var ready:(()->Void)?
    var onChange:(()->Void)?
    let page: URL
    let service: LibraryProcess
    let verifying: Bool
    let allowDisk: Bool
    let playback: SGatePlayback
    private(set) var mountEvents=[String]()
    private(set) var servingDisk=false
    private(set) var servingLocal=false
    #if PLAYERQA
    private(set) var verifiedLinks=[URL]()
    #endif
    private var permitted = [String:(String,Bool)]()
    var refreshWork: DispatchWorkItem?
    private var simulatorEvents:DispatchSourceFileSystemObject?
    private func observeMounts() {
        guard simulatorEvents==nil else{return}
        #if !PLAYERQA
        let base=service.root.appendingPathComponent("volumes")
        #else
        let useFixtures=FileManager.default.fileExists(atPath:service.root.appendingPathComponent("checks/native-sources").path)
        let base=service.root.appendingPathComponent(useFixtures ? "test-mounts":"volumes")
        #endif
        // Foundation aliases /private/tmp to /tmp. Compare physical paths without rewriting the mount.
        guard let canonical=realpath(base.path,nil) else{return}
        defer {free(canonical)}
        guard String(cString:canonical)==base.path else{return}
        #if PLAYERQA
        if verifying {mountEvents.append("armed")}
        #endif
        let descriptor=open(base.path,O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor>=0 else{return}
        let source=DispatchSource.makeFileSystemObjectSource(fileDescriptor:descriptor,
                       eventMask:[.write,.rename,.delete],queue:.main)
        source.setEventHandler { [weak self] in
            #if PLAYERQA
            self?.mountEvents.append("signal")
            #endif
            self?.volumeChanged()
        }
        source.setCancelHandler { close(descriptor) }
        simulatorEvents=source
        source.resume()
    }

    init(root: URL, instance: URL, resources: URL, verifying: Bool) {
        self.verifying = verifying
        #if VERIFY
        self.allowDisk=false
        #else
        self.allowDisk=true
        #endif
        self.service = LibraryProcess(root:root, instance:instance, resources:resources)
        self.playback=SGatePlayback(verifying:verifying)
        self.page = resources.appendingPathComponent("Library/index.html")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        #if !PLAYERQA
        let nativeSources=true
        #else
        let nativeSources=FileManager.default.fileExists(atPath:root.appendingPathComponent("checks/native-sources").path)
        #endif
        if nativeSources {
            config.userContentController.addUserScript(WKUserScript(source:"window.moraNativeSources=true",injectionTime:.atDocumentStart,forMainFrameOnly:true))
        }
        config.userContentController.addUserScript(WKUserScript(source:"window.isMoraHost=true", injectionTime:.atDocumentStart,forMainFrameOnly:true))
        #if VERIFY
        config.userContentController.addUserScript(WKUserScript(source:"window.failures=[];window.addEventListener('error',e=>failures.push([e.lineno,e.message?.slice(0,90)]))",injectionTime:.atDocumentStart,forMainFrameOnly:true))
        #endif
        let web = FrameWebView(frame: NSRect(x:0,y:0,width:1130,height:760), configuration:config)
        self.web = web
        super.init()
        web.setValue(false, forKey:"drawsBackground")
        playback.update = { [weak self] state, percent in
            guard let self else {return}
            self.web.callAsyncJavaScript("window.framePlayerState?.(state,percent,id)",
                arguments:["state":state,"percent":percent,"id":self.playback.currentID ?? ""], in:nil,in:.page,completionHandler:nil)
        }
        playback.drop = { [weak web] ticket,append in
            web?.callAsyncJavaScript("window.framePlayerDrop?.(ticket,append)",
                arguments:["ticket":ticket,"append":append], in:nil,in:.page,completionHandler:nil)
        }
        playback.choose = { [weak self] in
            self?.window?.makeKeyAndOrderFront(nil)
            self?.web.evaluateJavaScript("notice('将视频拖入播放列表，或右键选择「加入播放列表」')")
        }
        playback.save = { [weak self] version,seconds,completed in
            guard let self, let data=try? JSONSerialization.data(withJSONObject:[
                "method":"recordProgress","params":["version":version,"seconds":completed ? 0 : seconds]
            ]) else {return}
            self.service.submit(data) { [weak web=self.web] _,error in
                if error==nil {
                    web?.callAsyncJavaScript("window.frameProgress?.(version,seconds)",
                        arguments:["version":version,"seconds":completed ? 0 : seconds],in:nil,in:.page,completionHandler:nil)
                }
            }
        }
        web.navigationDelegate = self
        config.userContentController.addScriptMessageHandler(self, contentWorld:.page,name:"libraryV2")
        web.loadFileURL(page, allowingReadAccessTo:page.deletingLastPathComponent())
        #if !PLAYERQA
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.willUnmountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(self,selector:#selector(diskNotification(_:)),name:name,object:nil)
        }
        #endif
    }

    private func interruptPlayback() {
        // Closing the player checkpoints progress and clears the current queue.
        guard let id=playback.currentID,let version=playback.currentVersion else {return}
        let local=playback.usingLocal
        playback.stop("removed")
        web.callAsyncJavaScript("window.framePlaybackInterrupted?.(id,version,local)",
            arguments:["id":id,"version":version,"local":local],in:nil,in:.page,completionHandler:nil)
    }

    @objc func diskNotification(_ event:Notification) {
        // Stop only if the playing location disappears on reconciliation.
        volumeChanged()
    }

    @objc func volumeChanged() {
        // Workspace events signal a change only. The catalog independently whitelists roots.
        refreshWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.web.evaluateJavaScript("void window.frameVolumesChanged?.()")
        }
        refreshWork = item
        DispatchQueue.main.asyncAfter(deadline:.now()+0.18,execute:item)
    }

    func webView(_ webView:WKWebView, didFinish navigation:WKNavigation!) { ready?() }

    func webView(_ webView: WKWebView, decidePolicyFor navigation: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigation.targetFrame?.isMainFrame == true && navigation.request.url?.isFileURL == true && navigation.request.url?.path == page.path ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.isFileURL == true, message.frameInfo.request.url?.path == page.path,
              let body = message.body as? [String:Any], let method = body["method"] as? String else {
            replyHandler(nil,"Invalid request"); return
        }
        let values=body["params"] as? [String:Any] ?? [:]
        switch method {
        case "showFetch": showFetch?(); replyHandler(true,nil); return
        case "showSettings": settings?(values["pane"] as? String ?? "library");replyHandler(true,nil);return
        case "blurPosters": privacy?(values["enabled"] as? Bool ?? true);replyHandler(true,nil); return
        default: break
        }
        if ["playSGate","appendQueue","revealMedia"].contains(method) {
            guard allowDisk, let args=body["params"] as? [String:Any] else {
                replyHandler(nil,"Unavailable"); return
            }
            let rows=args["entries"] as? [[String:Any]] ?? [args]
            guard (1...250).contains(rows.count) else { replyHandler(nil,"Invalid queue");return }
            var entries=[SGatePlayback.Entry]()
            for row in rows {
                guard let entry=SGatePlayback.Entry(row),let source=permitted[entry.id],
                      source.0==entry.version,source.1==entry.local,
                      (entry.local ? servingLocal : servingDisk) else {
                    replyHandler(nil,"Unavailable");return
                }
                entries.append(entry)
            }
            if method=="revealMedia" {
                guard !verifying,let entry=entries.first else {replyHandler(nil,"Unavailable");return}
                let channel=SGateChannel(root:service.root,resources:service.resources)
                DispatchQueue.global(qos:.userInitiated).async {
                    defer {channel.stop()}
                    let url=try? channel.reveal(id:entry.id,version:entry.version,local:entry.local)
                    DispatchQueue.main.async {
                        guard let url else {replyHandler(nil,"Unavailable");return}
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                        replyHandler(true,nil)
                    }
                }
                return
            }
            if playback.open(entries,append:method=="appendQueue",replace:args["replace"] as? Bool == true) {replyHandler(true,nil)}
            else {replyHandler(nil,"Player unavailable")}
            return
        }
        if method=="stopSGate" {
            playback.stop()
            replyHandler(true,nil);return
        }
        if method=="selectCopy" && allowDisk { replyHandler(nil,"Metadata-only control");return }
        if method=="openLink" {
            guard let params=body["params"] as? [String:Any], let raw=params["url"] as? String,
                  let url=URL(string:raw), ["https","http"].contains(url.scheme?.lowercased()),
                  url.host?.isEmpty==false, url.user==nil, url.password==nil else {
                replyHandler(nil,"Invalid URL"); return
            }
            #if !PLAYERQA
            guard !verifying,NSWorkspace.shared.open(url) else {replyHandler(nil,"Cannot open");return}
            #else
            verifiedLinks.append(url)
            #endif
            replyHandler(true,nil); return
        }
        var methods=["snapshot","refresh","poll","selectCopy","edit","favorite","covers"]
        methods += ["fetchStatus","recoverSet","recoveryPreview","rehearseRecovery"]
        if method=="openLab" {
            guard !verifying else {replyHandler(nil,"Unavailable"); return}
            #if !PLAYERQA
            NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser)
            #else
            NSWorkspace.shared.open(service.root.appendingPathComponent("volumes"))
            #endif
            replyHandler(true,nil);return
        }
        if method=="chooseDirectory" || method=="chooseFile" {
            guard !verifying else {replyHandler(nil,"Unavailable"); return}
            let base=service.root.appendingPathComponent("volumes",isDirectory:true)
            let picker=NSOpenPanel()
            let file=method=="chooseFile"
            #if !PLAYERQA
            picker.title=file ? "选择已登记范围内移动后的视频":"选择要收录的目录"
            picker.message=file ? "只核对选定的视频。":"仅扫描所选目录。元数据写入所在卷的 .frame-meta/v2，原文件保持不变。"
            #else
            picker.title=file ? "选择已移动的视频" : "选择隔离片源目录";picker.directoryURL=base
            picker.message="为保护原片库，仅接受隔离目录下的模拟盘或子目录"
            #endif
            picker.canChooseFiles=file; picker.canChooseDirectories = !file; picker.resolvesAliases=false
            guard let window else {replyHandler(nil,"No host window");return}
            picker.beginSheetModal(for:window){ result in
                guard result == .OK,let u=picker.url else{replyHandler(false,nil);return}
                #if !PLAYERQA
                guard u.standardizedFileURL.path==u.resolvingSymlinksInPath().path else{replyHandler(nil,"unsafe-path");return}
                let submit: (Bool,Bool)->Void = { join,readOnly in
                    let args:[String:Any]=["path":u.path,"join":join,"readOnly":readOnly,"authorize":true]
                    let event:[String:Any]=["method":file ? "choosePosition":"approveSource","params":args]
                    guard let bytes=try? JSONSerialization.data(withJSONObject:event) else{replyHandler(nil,"bad-path");return}
                    self.service.submit(bytes,reply:replyHandler)
                }
                if file{submit(false,false);return}
                let confirm=NSAlert()
                confirm.messageText="登记片源目录"
                let root=(try? u.resourceValues(forKeys:[.volumeURLKey]))?.volume ?? u
                let folder=root.path=="/" ? FileManager.default.homeDirectoryForCurrentUser:root
                confirm.informativeText="范围 "+u.path+"\n资料 "+folder.appendingPathComponent(".frame-meta/v2").path+"\n只读接入不会重扫目录。"
                confirm.showsSuppressionButton=true
                confirm.suppressionButton?.title="共享盘号、别名、收藏与分类清单，其他参与盘可见成员标题"
                confirm.addButton(withTitle:"登记并允许写入资料")
                confirm.addButton(withTitle:"只读接入已有档案")
                confirm.addButton(withTitle:"取消")
                confirm.beginSheetModal(for:window){answer in
                    if answer == .alertThirdButtonReturn || answer == .cancel {replyHandler(false,nil);return}
                    submit(confirm.suppressionButton?.state == .on,answer == .alertSecondButtonReturn)
                }
                #else
                guard u.standardizedFileURL.path==u.resolvingSymlinksInPath().path,
                      u.path.hasPrefix(base.path+"/") else {replyHandler(nil,"outside-sandbox");return}
                let parts=u.pathComponents.dropFirst(base.pathComponents.count)
                guard let folder=parts.first,["Local","Travel","Archive"].contains(folder) || folder.range(of:"^History[0-9]{2}$",options:.regularExpression) != nil else {replyHandler(nil,"outside-sandbox");return}
                replyHandler(["slot":folder,"scope":parts.dropFirst().joined(separator:"/")],nil)
                #endif
            }
            return
        }
        methods += ["scan","step","scanControl","device","itemTags","remove","link","category","membership","resolveConflict",
                    "studioDemo","demoFetch","aiSetup","aiPreview","aiDiscard","aiStart","aiStep","aiControl","aiReview",
                    "locateFile","cloudView","clearCache","resolveVersion","syncNow","duplicates","titleReview"]
        var payload=body
        if method=="duplicates", let playing=playback.currentID {
            var params=values
            params["playingLocation"]=playing
            payload["params"]=params
        }
        guard methods.contains(method),
              let request=try? JSONSerialization.data(withJSONObject:payload) else {
            replyHandler(nil,"Unsupported operation"); return
        }
        service.submit(request) { [weak self] response,error in
            if let self, let envelope=response as? [String:Any],let info=envelope["external"] as? [String:Any] {
                #if PLAYERQA
                self.observeMounts()
                #endif
                self.permitted.removeAll(keepingCapacity:true)
                for local in [true,false] {
                    guard let origin=local ? info["local"] as? [String:Any] : info,
                          let rows=origin["files"] as? [String:[String:Any]] else {continue}
                    for (key,record) in rows where record["state"] as? String == "available" {
                        if let version=record["version"] as? String {
                            self.permitted[key]=(version,local)
                        }
                    }
                }
                self.servingDisk=info["state"] as? String=="connected"
                self.servingLocal=(info["local"] as? [String:Any])?["state"] as? String=="connected"
                if let playing=self.playback.currentID {
                    let source=self.permitted[playing]
                    let connected=self.playback.usingLocal ? self.servingLocal : self.servingDisk
                    if !connected || source?.0 != self.playback.currentVersion || source?.1 != self.playback.usingLocal {
                        self.interruptPlayback()
                    }
                }
            }
            if error == nil, ["favorite","edit","step","demoFetch","aiReview","device","itemTags","remove","clearCache","link"].contains(method) ||
                (method=="duplicates" && values["action"] != nil) { self?.onChange?() }
            replyHandler(response,error)
        }
    }

    func shutdown() {
        simulatorEvents?.cancel()
        refreshWork?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        web.configuration.userContentController.removeScriptMessageHandler(forName:"libraryV2",contentWorld:.page)
        playback.stop()
        service.stop()
    }
}
