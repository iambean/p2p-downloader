import Foundation
import ImageIO

/// Read only the local Frame thumbnails. Opening the queue must not
/// start playback, touch another disk, or open every movie on it.
actor FrameQueueCover {
    static let shared = FrameQueueCover()

    nonisolated static func get(_ url: URL) async -> CGImage? {
        await shared.cover(url)
    }
    private func cover(_ url: URL) -> CGImage? {
        #if PLAYERQA
        guard let tmp=ProcessInfo.processInfo.environment["TEST_ROOT"] else{return nil}
        let base=URL(fileURLWithPath:tmp)
        #else
        let base=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Mora/Frame-v2")
        #endif
        guard url.pathComponents.count==3, UUID(uuidString:url.pathComponents[1]) != nil else{return nil}
        let root=base.appendingPathComponent("cache")
        func read(_ file:URL)->Data?{
            guard let canonical=realpath(file.path,nil) else{return nil}
            defer{free(canonical)}
            guard String(cString:canonical)==file.path else{return nil}
            return try? Data(contentsOf:file,options:.mappedIfSafe)
        }
        guard let list=read(root.appendingPathComponent("queue-art.json")),
              let index=try? JSONSerialization.jsonObject(with:list) as? [String:String],
              let key=index[url.pathComponents[1]],key.count==64,key.allSatisfy(\.isHexDigit),
              let picture=read(root.appendingPathComponent("posters/"+key+".jpg")),
              let source=CGImageSourceCreateWithData(picture as CFData,nil) else{return nil}
        return CGImageSourceCreateThumbnailAtIndex(source,0,[
            kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:160] as CFDictionary)
    }
}
