import Foundation
import AVFoundation
import UniformTypeIdentifiers

/// Binds playback and seek requests to one authorized Frame location.
final class SGateChannel: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let lock = NSLock()
    // Playback, scrub previews and VLC may request independent ranges.
    private let ranges = NSLock()
    private var cancelled = false
    private let root: URL
    private let resources: URL
    private(set) var size: Int64 = 0
    private(set) var hashedBytes: Int64 = 0

    enum Failure: Error { case stopped, unavailable, badPacket }
    init(root: URL, resources: URL) {
        self.root = root
        self.resources = resources
    }

    static var libraryRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Mora/Frame-v2")
    }

    func start(mode: String) throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var vars = ["ORIGINAL":home+"/.frame-meta", "DATABASE":home+"/Library/Application Support/FRAME",
                    "P2P":home+"/.local/share/p2p-downloader", "PREFS":home+"/Library/Preferences/com.xinfan.p2p-downloads.plist",
                    "SEED":home+"/.local/share/frame-v2-rehearsals", "DESKTOP":home+"/Desktop", "DOWNLOADS":home+"/Downloads"]
        vars["STATE"]=root.path
        process.executableURL = URL(fileURLWithPath:"/usr/bin/sandbox-exec")
        process.arguments = vars.flatMap { ["-D", $0.key+"="+$0.value] } +
            ["-f",resources.appendingPathComponent("readonly.sb").path, "/opt/homebrew/bin/python3","-IBS",
             resources.appendingPathComponent("readonly_host.py").path, mode]
        process.currentDirectoryURL = root
        process.environment = ["PATH":"/opt/homebrew/bin:/usr/bin:/bin","LANG":"en_US.UTF-8",
                               "HOME":root.appendingPathComponent("home").path, "TMPDIR":root.appendingPathComponent("tmp").path,
                               "FRAME_V2_LAB":root.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw Failure.stopped }
        try process.run()
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {return}
        cancelled = true
        if process.isRunning {process.terminate()}
    }
    deinit { stop() }

    private func exact(_ count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try output.fileHandleForReading.read(upToCount:count-data.count),!chunk.isEmpty else {
                throw Failure.unavailable
            }
            data.append(chunk)
        }
        return data
    }
    private func receive() throws -> Data {
        let count = try exact(4).reduce(0) { $0*256 + Int($1) }
        guard count>0,count<=1024*1024 else {throw Failure.badPacket}
        return try exact(count)
    }
    private func dictionary() throws -> [String:Any] {
        guard let body=try JSONSerialization.jsonObject(with:receive()) as? [String:Any] else {
            throw Failure.badPacket
        }
        return body
    }
    func prepare(item:String, version:String, local:Bool, progress:(Int)->Void) throws {
        try start(mode:"stream")
        var command:[String:Any]=["item":item,"version":version,"local":local]
        #if DRIVEQA
        if CommandLine.arguments.dropFirst().first=="controls" {command["forceFull"]=true}
        #endif
        let req=try JSONSerialization.data(withJSONObject:command)
        try input.fileHandleForWriting.write(contentsOf:req+Data([10]))
        while true {
            let body=try dictionary()
            if let value=body["progress"] as? Int {progress(value);continue}
            guard body["ready"] as? Bool == true, let n=body["size"] as? Int64, n>0,
                  let hashed=body["hashedBytes"] as? Int64, hashed==0 || hashed==n else {throw Failure.badPacket}
            size=n
            hashedBytes=hashed
            return
        }
    }
    func reveal(id:String,version:String,local:Bool)throws ->URL {
        try start(mode:"reveal")
        let req=try JSONSerialization.data(withJSONObject:["item":id,"version":version,"local":local])
        try input.fileHandleForWriting.write(contentsOf:req+Data([10]))
        guard let path=try dictionary()["path"] as? String, path.hasPrefix("/") else {throw Failure.badPacket}
        return URL(fileURLWithPath:path)
    }
    func read(at offset:Int64, count:Int) throws ->Data {
        ranges.lock()
        defer {ranges.unlock()}
        guard offset>=0,count>0,count<=524288,offset<=size-Int64(count) else {throw Failure.badPacket}
        var pos=offset.bigEndian, n=UInt32(count).bigEndian
        let data=withUnsafeBytes(of:&pos){Data($0)} + withUnsafeBytes(of:&n){Data($0)}
        try input.fileHandleForWriting.write(contentsOf:data)
        let payload=try receive()
        guard payload.count==count else {throw Failure.badPacket}
        return payload
    }
}

final class SGateLoader: NSObject, AVAssetResourceLoaderDelegate {
    let channel: SGateChannel
    let queue=DispatchQueue(label:"dev.frame.readonly.media",qos:.userInitiated)
    private let io=DispatchQueue(label:"dev.frame.readonly.ranges",qos:.userInitiated)
    var onError:(()->Void)?
    init(channel:SGateChannel) {self.channel=channel}

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url?.scheme=="frame-local" else {return false}
        let length=channel.size
        if let info=request.contentInformationRequest {
            info.contentType=UTType(filenameExtension:request.request.url?.pathExtension ?? "")?.identifier ?? UTType.mpeg4Movie.identifier
            info.contentLength=length
            info.isByteRangeAccessSupported=true
        }
        guard let data=request.dataRequest else { request.finishLoading(); return true }
        let offset=max(data.requestedOffset,data.currentOffset)
        guard offset>=0,offset<=length,data.requestedOffset>=0,data.requestedLength>=0 else {
            request.finishLoading(with:SGateChannel.Failure.badPacket);return true
        }
        let limit = data.requestsAllDataToEndOfResource ? length :
            min(length,data.requestedOffset + min(length,Int64(data.requestedLength)))
        // Cancellation must remain responsive while AVFoundation seeks across
        // a long file. Never allocate the full requested range.
        io.async { [weak self] in
            guard let self else { return }
            do {
                var cursor=offset
                while cursor<limit && !request.isCancelled {
                    let bytes=try self.channel.read(at:cursor,count:Int(min(524288,limit-cursor)))
                    if request.isCancelled { return }
                    data.respond(with:bytes)
                    cursor+=Int64(bytes.count)
                }
                if !request.isCancelled {request.finishLoading()}
            } catch {
                if !request.isCancelled {
                    request.finishLoading(with:error)
                    self.onError?()
                }
            }
        }
        return true
    }
}
