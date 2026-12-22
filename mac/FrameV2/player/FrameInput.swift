import AVFoundation
import Foundation
import SwiftVLC

/// A single opened read-only channel supplies AVFoundation, previews and VLC.
/// This code is compiled only into the Frame V2 copy of ChaosPlayerCore.
@MainActor
public final class FrameInput {
    private let channel: SGateChannel?
    private let loader: SGateLoader?
    public let asset: AVURLAsset
    public internal(set) var triedNative = false
    private let source: FrameByteSource?
    public var hashedBytes: Int64 { channel?.hashedBytes ?? 0 }
    public func media() throws -> Media {
        if let source {return try source.media()}
        return try Media(url:asset.url)
    }
    public func close() { channel?.stop() }
    public static func signal(_ state: String, url: URL?, percent: Int = 0) {
        var fields: [String:Any] = ["state":state, "percent":percent]
        if let url { fields["url"]=url }
        NotificationCenter.default.post(name:NSNotification.Name("FrameV2Playback"),object:nil,userInfo:fields)
    }

    public nonisolated static func permits(_ url:URL,native:Bool)->Bool {
        if url.scheme=="frame-local" {return true}
        guard native,url.user==nil,url.password==nil else{return false}
        if url.isFileURL{
            #if !PLAYERQA
            return url.host==nil || url.host=="" || url.host=="localhost"
            #else
            guard let root=ProcessInfo.processInfo.environment["TEST_ROOT"] else{return false}
            guard let physical=realpath(url.path,nil) else{return false}
            defer{free(physical)}
            let canonical=String(cString:physical)
            guard canonical.hasPrefix(root+"/") else{return false}
            return canonical==url.path || (root.hasPrefix("/private/tmp/") && canonical=="/private"+url.path)
            #endif
        }
        return url.scheme=="http" && url.host=="127.0.0.1" && url.port != nil &&
            url.pathComponents.count==4 && UUID(uuidString:url.pathComponents[1]) != nil &&
            Int(url.pathComponents[2]) != nil && url.lastPathComponent.hasPrefix("media")
    }
    public init(url: URL) throws {
        if url.scheme != "frame-local" {
            guard Self.permits(url,native:true) else{throw CocoaError(.fileReadNoPermission)}
            channel=nil;loader=nil;source=nil
            asset=AVURLAsset(url:url)
            return
        }
        guard url.scheme=="frame-local", ["local","external"].contains(url.host),
              url.pathComponents.count==3, UUID(uuidString:url.pathComponents[1]) != nil,
              UUID(uuidString:url.deletingPathExtension().lastPathComponent) != nil,
              let resources=Bundle.main.resourceURL else {throw CocoaError(.fileReadNoPermission)}
        #if !PLAYERQA
        let root=SGateChannel.libraryRoot
        #else
        let root=URL(fileURLWithPath:ProcessInfo.processInfo.environment["TEST_ROOT"]!)
        #endif
        let pipe=SGateChannel(root:root,resources:resources)
        self.channel=pipe
        let access=SGateLoader(channel:pipe)
        loader=access
        asset=AVURLAsset(url:url)
        asset.resourceLoader.setDelegate(access,queue:access.queue)
        source=FrameByteSource(lengthProvider: {pipe.size}, read: {offset,count in
            try pipe.read(at:offset,count:count)
        })
        access.onError={ [weak self] in
            Task { @MainActor in
                if self != nil { FrameInput.signal("read-failed",url:url) }
            }
        }
    }

    public func prepare() async throws {
        guard let pipe=channel else{return}
        let url=asset.url
        Self.signal("opening",url:url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
                DispatchQueue.global(qos:.userInitiated).async { [weak self] in
                    do {
                        try pipe.prepare(item:url.pathComponents[1],version:url.deletingPathExtension().lastPathComponent,
                                         local:url.host=="local") { percent in
                            Task { @MainActor [weak self] in
                                if self != nil { FrameInput.signal("checking",url:url,percent:percent) }
                            }
                        }
                        continuation.resume()
                    } catch {
                        pipe.stop()
                        continuation.resume(throwing:error)
                    }
                }
            }
        } onCancel: { pipe.stop() }
    }
}
