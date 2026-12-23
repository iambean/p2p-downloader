import AppKit
import SwiftUI
import WebKit
import P2PCore
import Combine

enum FrameProfile {
    static var version:String {
        let version=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String
        return version.map{"Mora "+$0} ?? "Mora"
    }
    static var verifying:Bool {
        #if PLAYERQA
        true
        #else
        false
        #endif
    }
    static var queue:URL {
        #if !PLAYERQA
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/p2p-downloader")
        #else
        return root.appendingPathComponent("queue")
        #endif
    }
    static let root:URL = {
        #if PLAYERQA
        let path=ProcessInfo.processInfo.environment["TEST_ROOT"] ?? ""
        guard path.hasPrefix("/private/tmp/frame-studio-test-"),URL(fileURLWithPath:path).deletingLastPathComponent().path=="/private/tmp" else {exit(64)}
        let root=URL(fileURLWithPath:path)
        #else
        let root=SGateChannel.libraryRoot
        #endif
        let fm=FileManager.default
        do {
            var folders=["","home","tmp","cache","volumes"]
            #if PLAYERQA
            folders+=["queue","volumes/Local","volumes/Local/Fetch"]
            #endif
            for relative in folders {
                let dir=relative.isEmpty ? root : root.appendingPathComponent(relative)
                if !fm.fileExists(atPath:dir.path){
                    try fm.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                }
                guard let resolved=realpath(dir.path,nil) else{throw CocoaError(.fileNoSuchFile)}
                defer{free(resolved)}
                guard String(cString:resolved)==dir.path else{throw CocoaError(.fileReadNoPermission)}
            }
        }catch{NSLog("Mora: cannot initialize the Frame library");exit(73)}
        return root
    }()
}

@MainActor
final class MoraFrameHost {
    weak var model:AppModel?
    weak var classic:WKWebView?
    let library:LibraryWindow
    var onSettings:((MoraSettingsPane)->Void)?
    private var privacyObserver:AnyCancellable?
    private var pending:DispatchWorkItem?
    private var coverBlur=CoverBlurSettings()
    init(model:AppModel) {
        self.model=model
        let root=FrameProfile.root
        library=LibraryWindow(root:root,instance:root.appendingPathComponent("cache"),
                              resources:Bundle.main.resourceURL!,verifying:FrameProfile.verifying)
        library.ready={ [weak self] in
            self?.syncBlur()
            self?.readArchiveStatus()
        }
        library.privacy={ [weak model] value in model?.setCoverBlurEnabled(value) }
        library.showFetch={ [weak model] in model?.downloadQueueVisible=true }
        library.settings={ [weak self] pane in self?.onSettings?(pane=="downloads" ? .downloads:.library) }
        library.onChange={ [weak self] in self?.scheduleLegacyReload() }
        privacyObserver=model.$coverBlur.sink{[weak self] settings in
            self?.coverBlur=settings
            self?.syncBlur()
        }
    }
    func syncBlur(){
        library.web.evaluateJavaScript("window.syncMoraPrivacy?.(\(coverBlur.enabled),\(coverBlur.radius))")
        classic?.evaluateJavaScript("window.setMoraCoverBlur?.(\(coverBlur.radius),\(coverBlur.enabled))")
    }
    func choose(_ page:String){
        guard let model,["v2","classic","drive"].contains(page) else{return}
        guard !model.archiveStatus.frozen else {return}
        model.downloadQueueVisible=false
        model.framePage=page
        if !FrameProfile.verifying {UserDefaults.standard.set(page,forKey:"frame.page")}
        if page=="v2" {library.web.evaluateJavaScript("void window.frameVolumesChanged?.()")}
        else {showLegacy()}
    }
    func showLegacy(){
        guard let model,model.framePage != "v2" else{return}
        classic?.evaluateJavaScript("window.framePage?.('\(model.framePage=="drive" ? "cloud":"media")')")
    }
    func scheduleLegacyReload(){
        pending?.cancel()
        let job=DispatchWorkItem{ [weak self] in
            guard let self,self.model?.framePage=="classic" else{return}
            self.classic?.evaluateJavaScript("void refresh()")
        }
        pending=job
        DispatchQueue.main.asyncAfter(deadline:.now()+0.18,execute:job)
    }
    func panel(_ key:String){
        choose("v2")
        guard ["diskButton","aiButton","recoverLibrary"].contains(key) else{return}
        library.web.evaluateJavaScript("window.framePanel?.('\(key)')")
    }
    func playDownload(_ url:URL)async throws{
        #if !PLAYERQA
        let selected:[String:Any] = try await withCheckedThrowingContinuation { cont in
            request("choosePosition",["path":url.path]) { value,_ in
                if let position=value as? [String:Any]{cont.resume(returning:position)}
                else{cont.resume(throwing:BridgeFailure.message("请先确认成品已收录。"))}
            }
        }
        let ok:Any?=try await library.web.callAsyncJavaScript("return await window.frameDownload(slot,scope)",arguments:selected,in:nil,contentWorld:.page)
        #else
        let container=FrameProfile.root.appendingPathComponent("volumes")
        guard url.path.hasPrefix(container.path+"/"),url.standardizedFileURL.path==url.resolvingSymlinksInPath().path else{throw BridgeFailure.message("当前文件不在隔离目录中。")}
        let parts=url.pathComponents.dropFirst(container.pathComponents.count)
        guard let slot=parts.first else{throw BridgeFailure.message("找不到这个模拟盘。")}
        let ok:Any?=try await library.web.callAsyncJavaScript("return await window.frameDownload(slot,path)",arguments:["slot":slot,"path":parts.dropFirst().joined(separator:"/")],in:nil,contentWorld:.page)
        #endif
        guard ok as? Bool==true else {throw BridgeFailure.message("成品尚未入库。请检查任务中的片库状态。")}
    }
    func request(_ method:String,_ params:[String:Any],_ reply:@escaping (Any?,String?)->Void) {
        guard let data=try? JSONSerialization.data(withJSONObject:["method":method,"params":params]) else{reply(nil,"Invalid parameters");return}
        library.service.submit(data,reply:reply)
    }
    func classicRequest(_ method:String, _ args:[String:Any],_ reply:@escaping (Any?,String?)->Void) {
        if model?.archiveStatus.frozen==true && !["snapshot","media_posters","openMediaLink","scan_status","savePreviewBlur","openVideoOriginalFrame"].contains(method){
            reply(nil,"当前只读，返回 Frame V2 后可继续操作。");return
        }
        switch method {
        case "snapshot":
            let known=args["known"] as? String
            request("classic",known.map { ["known":$0] } ?? [:],reply)
        case "media_posters":
            let ids=args["asset_uuids"] as? [String] ?? []
            if ids.isEmpty {reply([String:String](),nil);return}
            request("covers",["ids":Array(ids.prefix(24))],reply)
        case "set_favorite":
            guard let id=args["asset_uuid"] as? String,let selected=args["selected"] as? Bool else{reply(nil,"Invalid choice");return}
            request("favorite",["id":id,"selected":selected,"incremental":true]){ [weak self] value,err in
                if err==nil {
                    self?.library.web.callAsyncJavaScript("window.frameFavoriteChanged?.(id,selected)",
                        arguments:["id":id,"selected":selected],in:nil,in:.page,completionHandler:nil)
                }
                reply(value,err)
            }
        case "openSourceManager":panel("diskButton");reply(true,nil)
        case "openSettings":onSettings?(args["pane"] as? String=="accounts" ? .accounts:.library);reply(true,nil)
        case "savePreviewBlur":model?.setCoverBlurEnabled(args["enabled"] as? Bool ?? true);reply(true,nil)
        case "endPlaybackDrag":reply(true,nil)
        case "scan_status":reply(["phase":"idle"],nil)
        case "cloudStatus","cloudFolder","cloudThumbnails","copyCloudImage","cloudFolderMenu",
             "cancelCloudFolderMenu","playCloudFolder","showCloudSlideshow","openCloudItem":
            let params=args,replyHandler=reply
            Task {
                do {
                    switch method {
                    case "cloudStatus":
                        replyHandler(FrameCloudDrive.shared.status(), nil)
                    case "cloudFolder":
                        replyHandler(try await FrameCloudDrive.shared.folder(params["id"] as? String, refresh: params["refresh"] as? Bool == true), nil)
                    case "cloudThumbnails":
                        replyHandler(await FrameCloudDrive.shared.thumbnails(params["ids"] as? [String] ?? []), nil)
                    case "copyCloudImage":
                        guard let id = params["id"] as? String, !id.isEmpty else {
                            throw FrameCloudDrive.Failure.itemUnavailable
                        }
                        try await FrameCloudDrive.shared.copyImage(id)
                        replyHandler(true, nil)
                    case "cloudFolderMenu":
                        guard let id = params["id"] as? String, !id.isEmpty,
                              let requestID = params["requestID"] as? String, !requestID.isEmpty else {
                            throw FrameCloudDrive.Failure.itemUnavailable
                        }
                        replyHandler(try await FrameCloudDrive.shared.folderMenu(id, requestID: requestID), nil)
                    case "cancelCloudFolderMenu":
                        guard let requestID = params["requestID"] as? String, !requestID.isEmpty else {
                            replyHandler(false, nil)
                            return
                        }
                        FrameCloudDrive.shared.cancelFolderMenu(requestID)
                        replyHandler(true, nil)
                    case "playCloudFolder", "showCloudSlideshow":
                        try await FrameCloudDrive.shared.openBatch(images: method == "showCloudSlideshow",
                                                                    id: params["id"] as? String,
                                                                    requestID: params["requestID"] as? String)
                        replyHandler(true, nil)
                    case "openCloudItem":
                        guard let id = params["id"] as? String else { throw FrameCloudDrive.Failure.itemUnavailable }
                        try await FrameCloudDrive.shared.openItem(id)
                        replyHandler(true, nil)
                    default: replyHandler(nil,"Unknown Drive action")
                    }
                } catch {replyHandler(nil,error.localizedDescription)}
            }
        case "openSequence","revealLibraryFile":
            let ids=args["ids"] as? [String] ?? [args["id"] as? String ?? ""]
            let action=method
            Task{
                do{
                    let value:Any?=try await library.web.callAsyncJavaScript("return await window.frameClassic(action,ids)",arguments:["action":action,"ids":ids],in:nil,contentWorld:.page)
                    if value as? Bool == true {reply(true,nil)}else{reply(nil,"请在 Frame V2 中核对文件位置。")}
                }catch{reply(nil,"当前条目不可播放。")}
            }
        case "openMediaLink":
            guard !FrameProfile.verifying,let raw=args["url"] as? String,let url=URL(string:raw),
                  ["https","http"].contains(url.scheme?.lowercased()),url.host != nil,url.user==nil,url.password==nil else{reply(nil,"Invalid URL");return}
            reply(NSWorkspace.shared.open(url),nil)
        case "openVideoOriginalFrame":
            guard let id=args["id"] as? String, let model else{reply(false,nil);return}
            request("covers",["ids":[id]]) { data,error in
                guard let image=(data as? [String:String])?[id],let comma=image.firstIndex(of:","),
                      let bytes=Data(base64Encoded:String(image[image.index(after:comma)...])) else{reply(false,error);return}
                if !FrameProfile.verifying {
                    MoraImagePreview.shared.openCachedCover(bytes,title:"缓存封面",localization:model.l)
                }
                reply(true,nil)
            }
        default:reply(nil,"此操作可在 Frame V2 中完成。")
        }
    }
}

struct MountedFrame:NSViewRepresentable {
    let host:MoraFrameHost
    func makeNSView(context:Context)->WKWebView {host.library.web}
    func updateNSView(_ view:WKWebView,context:Context) {}
}
struct IntegratedLibrary:View {
    @ObservedObject var model:AppModel
    let session:FrameLibrarySession
    @State private var showVersions=false
    let openSettings:@MainActor (MoraSettingsPane,Bool)->Void
    var body:some View {
        let host=model.frame
        VStack(spacing:0){
            MoraMasthead(subtitle:"Frame · 片库")
            HStack(spacing:5) {
                if model.archiveStatus.frozen {
                    Label("0.5.3 快照 · 只读",systemImage:"lock").foregroundStyle(MoraStyle.coral)
                    Spacer()
                    Text("V2 编辑已保留").foregroundStyle(MoraStyle.muted)
                    control("返回 V2","arrow.uturn.backward"){showVersions=true}
                }else{
                    tab("v2","Frame V2","square.grid.2x2")
                    tab("classic","经典片库","rectangle.split.3x1")
                    tab("drive","云盘","cloud")
                    Spacer()
                    control("片库版本","clock.arrow.circlepath"){showVersions=true}
                    control("AI 整理","sparkles"){host.panel("aiButton")}
                    control("片源管理","externaldrive"){host.panel("diskButton")}
                }
                Button{openSettings(.general,false)} label:{Image(systemName:"gearshape").frame(width:28,height:26)}
                    .buttonStyle(.plain).help("设置").accessibilityLabel("设置").accessibilityIdentifier("mora-settings")
            }
            .font(.system(size:12,weight:.medium)).foregroundStyle(MoraStyle.paper)
            .padding(.horizontal,16).frame(height:44).background(MoraStyle.island)
            Rectangle().fill(MoraStyle.rule).frame(height:1)
            ZStack{
                MountedFrame(host:host)
                    .opacity(model.framePage=="v2" ? 1:0)
                    .allowsHitTesting(model.framePage=="v2")
                    .accessibilityHidden(model.framePage != "v2")
                if model.framePage != "v2"{
                    FrameLibraryView(model:model,session:session,openSettings:openSettings)
                        .id(model.language.rawValue+String(model.archiveStatus.frozen))
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
        .onChange(of:model.downloadQueueVisible){ _,visible in
            if !visible {host.library.web.evaluateJavaScript("void window.frameVolumesChanged?.()");host.scheduleLegacyReload()}
        }
        .onAppear {host.syncBlur()}
        .sheet(isPresented:$showVersions){ArchiveVersions(model:model)}
    }
    private func tab(_ key:String,_ title:String,_ symbol:String)->some View{
        let on=model.framePage==key
        return Button {model.frame.choose(key)} label:{
            Label(title,systemImage:symbol).padding(.horizontal,10).frame(height:28)
                .background(on ? MoraStyle.coral.opacity(0.15) : .clear,in:RoundedRectangle(cornerRadius:7))
                .foregroundStyle(on ? MoraStyle.coral : MoraStyle.paper)
        }.buttonStyle(.plain).accessibilityIdentifier("frame-"+key)
    }
    private func control(_ title:String,_ symbol:String,action:@escaping ()->Void)->some View{
        Button(action:action){Label(title,systemImage:symbol).frame(height:28).padding(.horizontal,8)}
            .buttonStyle(.plain).accessibilityLabel(title)
    }
}
