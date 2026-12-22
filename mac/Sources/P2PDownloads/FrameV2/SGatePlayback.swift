import AppKit
import AVFoundation

/// The web view passes identifiers only. ChaosPlayer opens each queue entry
/// lazily through the same sandboxed reader used by the V2 volume monitor.
@MainActor
final class SGatePlayback: NSObject {
    private(set) var currentID: String?
    private(set) var currentVersion: String?
    private(set) var usingLocal=false
    private(set) var isReady=false
    var update: ((String,Int)->Void)?
    var drop: ((String,Bool)->Void)?
    var choose: (()->Void)?
    var save: ((String,Double,Bool)->Void)?
    private var startup:Task<Void,Never>?
    private let verifying: Bool
    private let bundle:Bundle?
    private var module:NSObject.Type? { bundle?.principalClass as? NSObject.Type }
    private var window:NSWindow? { call("frameWindow") as? NSWindow }

    init(verifying:Bool) {
        self.verifying=verifying
        let url=Bundle.main.builtInPlugInsURL?.appendingPathComponent("MoraPlayback.bundle")
        bundle=url.flatMap(Bundle.init(url:))
        super.init()
        let center=NotificationCenter.default
        for name in ["FrameV2Playback","MoraPlaybackProgress","MoraPlaybackChooseQueueFiles","MoraPlaybackLibraryDrop"] {
            center.addObserver(self, selector:#selector(message(_:)), name:.init(name), object:nil)
        }
    }

    @discardableResult
    func call(_ method:String, _ args:NSDictionary?=nil) -> AnyObject? {
        let sel=NSSelectorFromString(method)
        guard let module, module.responds(to:sel) else {return nil}
        if let args {return module.perform(sel,with:args)?.takeUnretainedValue()}
        return module.perform(sel)?.takeUnretainedValue()
    }

    @objc private func message(_ event:Notification) {
        let data=event.userInfo ?? [:]
        switch event.name.rawValue {
        case "FrameV2Playback":
            guard let state=data["state"] as? String else {return}
            if state=="stopped" {
                currentID=nil;currentVersion=nil;usingLocal=false;isReady=false
            } else if let url=data["url"] as? URL, url.scheme != "frame-local" {
                startup?.cancel()
                currentID=nil;currentVersion=nil;usingLocal=false;isReady=state=="playing"
            } else if let url=data["url"] as? URL, url.pathComponents.count==3 {
                let id=url.pathComponents[1]
                let version=url.deletingPathExtension().lastPathComponent
                guard state=="opening" || (currentID==id && currentVersion==version && usingLocal==(url.host=="local")) else {return}
                currentID=id;currentVersion=version;usingLocal=url.host=="local";isReady=state=="playing"
                #if DRIVEQA
                if state=="playing",let item=player?.currentItem {
                    let output=AVPlayerItemVideoOutput(pixelBufferAttributes:nil)
                    item.add(output)
                    videoOutput=output
                }
                #endif
            }
            if state != "checking" {
                startup?.cancel()
                startup=nil
            }
            if state=="loading" {
                // The previous 30-second decoder timeout starts after source verification.
                startup=Task { [weak self] in
                    do {try await Task.sleep(for:.seconds(30))} catch {return}
                    if !Task.isCancelled {self?.stop("timeout")}
                }
            }
            update?(state,data["percent"] as? Int ?? 0)
        case "MoraPlaybackProgress":
            if let key=data["key"] as? String,let seconds=data["seconds"] as? Double,
               let completed=data["completed"] as? Bool, seconds.isFinite, seconds>=0 {
                if UUID(uuidString:key) != nil {save?(key,seconds,completed)}
            }
        case "MoraPlaybackChooseQueueFiles":choose?()
        case "MoraPlaybackLibraryDrop":
            guard let target=event.object as? NSWindow, target===window,
                  let ticket=data["ticket"] as? String,let append=data["append"] as? Bool else{return}
            drop?(ticket,append)
        default:break
        }
    }

    struct Entry {
        let id:String
        let local:Bool
        let version:String
        let title:String
        let seconds:Double
        let ext:String
        init?(_ p:[String:Any]) {
            guard let id=p["id"] as? String,let version=p["version"] as? String,
                  UUID(uuidString:id) != nil,UUID(uuidString:version) != nil,
                  let local=p["local"] as? Bool else {return nil}
            self.id=id; self.version=version; self.local=local
            self.title=String((p["title"] as? String ?? "Frame").prefix(512))
            let start=p["seconds"] as? Double ?? 0
            self.seconds=start.isFinite && start>0 ? start : 0
            let suffix=(p["ext"] as? String ?? "mp4").lowercased()
            guard ["mp4","mov","m4v","webm","mkv","avi","m4a","rm","rmvb","wmv","mp3","ts","flv"].contains(suffix) else{return nil}
            self.ext=suffix
        }
        var url:URL {
            URL(string:"frame-local://\(local ? "local" : "external")/\(id)/\(version).\(ext)")!
        }
    }

    func open(_ entries:[Entry],append:Bool=false,replace:Bool=false) -> Bool {
        guard let head=entries.first else {return false}
        if !append {MoraMediaPlayer.stopCloudPlayback()}
        var payload:[String:Any]=["urls":entries.map(\.url),"titles":entries.map(\.title),
            "resumePositions":entries.map(\.seconds),"positionKeys":entries.map(\.version),"language":"zh-Hans"]
        if append, let target=window {
            payload["window"]=target
            return (call("appendMedia:",payload as NSDictionary) as? NSNumber)?.boolValue == true
        }
        if !append,!replace,currentID==head.id,currentVersion==head.version,usingLocal==head.local,
           head.seconds==0,isReady,let target=window {
            if !verifying {
                if target.isMiniaturized {target.deminiaturize(nil)}
                NSApp.activate(ignoringOtherApps:true)
                target.makeKeyAndOrderFront(nil)
            }
            update?("playing",100)
            return true
        }
        guard (call("presentMedia:",payload as NSDictionary) as? NSNumber)?.boolValue == true else {return false}
        currentID=head.id;currentVersion=head.version;usingLocal=head.local;isReady=false
        return true
    }

    func stop(_ reason:String="stopped") {
        guard currentID != nil || bundle?.isLoaded==true else{return}
        startup?.cancel()
        startup=nil
        call("closeFrameWindow")
        currentID=nil;currentVersion=nil;usingLocal=false;isReady=false
        if reason != "stopped" {update?(reason,0)}
    }

    #if DRIVEQA || PLAYERQA
    var info:NSDictionary {call("frameStatus") as? NSDictionary ?? [:]}
    var player: AVPlayer? {info["player"] as? AVPlayer}
    var videoOutput: AVPlayerItemVideoOutput?
    var hashedBytes:Int64 {info["hashed"] as? Int64 ?? -1}
    func closeForTest(){window?.close()}
    var foregroundAttached: Bool {window?.isKeyWindow==true && window?.isVisible==true && window?.alphaValue==1 && player?.isMuted==true}
    var hiddenPlayerAttached:Bool {window?.alphaValue==0 && player?.isMuted==true}
    #endif
}
