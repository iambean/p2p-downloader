import Foundation
import Darwin

// Running only between explicit Start and Stop. EOF ends the server even after a client crash.
actor FrameShare {
    static let shared=FrameShare()
    private var child:Process?
    private var input:Pipe?
    private var value:[String:Any]=["running":false]
    private func stop(){
        try? input?.fileHandleForWriting.close()
        if let p=child,p.isRunning{p.waitUntilExit()}
        child=nil;input=nil;value=["running":false]
    }
    private func address() throws -> String {
        #if !PLAYERQA
        var first:UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first)==0 else{throw CocoaError(.fileReadUnknown)}
        defer{freeifaddrs(first)}
        var next=first
        while let entry=next?.pointee{
            next=entry.ifa_next
            guard String(cString:entry.ifa_name).hasPrefix("en"),let addr=entry.ifa_addr,
                  addr.pointee.sa_family==AF_INET,entry.ifa_flags & UInt32(IFF_UP) != 0 else{continue}
            var name=[CChar](repeating:0,count:Int(NI_MAXHOST))
            guard getnameinfo(addr,socklen_t(addr.pointee.sa_len),&name,socklen_t(name.count),nil,0,NI_NUMERICHOST)==0 else{continue}
            let ip=String(cString:name),parts=ip.split(separator:".").compactMap{Int($0)}
            guard parts.count==4 else{continue}
            if parts[0]==10 || (parts[0]==192 && parts[1]==168) || (parts[0]==172 && (16...31).contains(parts[1])){return ip}
        }
        throw FrameArchive.Failure(detail:"未发现可共享的局域网，请检查网络连接。")
        #else
        return "127.0.0.1"
        #endif
    }
    func request(_ action:String) throws -> [String:Any] {
        if action=="stop" || child?.isRunning != true {stop()}
        guard action=="start",child==nil else{return value}
        let root=FrameProfile.root, home=FileManager.default.homeDirectoryForCurrentUser.path
        guard let res=Bundle.main.resourceURL else{throw CocoaError(.fileReadUnknown)}
        let p=Process(),channel=Pipe(),out=Pipe()
        let params=["STATE":root.path,"ORIGINAL":home+"/.frame-meta","DATABASE":home+"/Library/Application Support/FRAME",
                    "P2P":home+"/.local/share/p2p-downloader","PREFS":home+"/Library/Preferences/com.xinfan.p2p-downloads.plist",
                    "SEED":home+"/.local/share/frame-v2-rehearsals","DESKTOP":home+"/Desktop","DOWNLOADS":home+"/Downloads"]
        p.executableURL=URL(fileURLWithPath:"/usr/bin/sandbox-exec")
        p.arguments=params.flatMap{["-D",$0.key+"="+$0.value]}+["-f",res.appendingPathComponent("share.sb").path,
                      "/opt/homebrew/bin/python3","-IBS",res.appendingPathComponent("frame_share.py").path,try address()]
        p.environment=["FRAME_V2_LAB":root.path,"HOME":root.appendingPathComponent("home").path,
                       "TMPDIR":root.appendingPathComponent("tmp").path,"PATH":"/opt/homebrew/bin:/usr/bin:/bin"]
        p.currentDirectoryURL=root
        p.standardInput=channel;p.standardOutput=out;p.standardError=FileHandle.nullDevice
        try p.run()
        child=p;input=channel
        guard let row=try? JSONSerialization.jsonObject(with:out.fileHandleForReading.availableData) as? [String:Any],
              row["running"] as? Bool==true,p.isRunning else{
            stop();throw FrameArchive.Failure(detail:"未能开启共享，请确认 V2 片库可用。")
        }
        value=row
        return row
    }
}
