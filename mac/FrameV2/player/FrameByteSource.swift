import Foundation
import CLibVLC

/// Compiled into the isolated SwiftVLC module so the Media initializer can remain internal.
/// libVLC may reopen the same media. The opaque key is never a dereferenced object pointer.
public final class FrameByteSource: Sendable {
    private final class WeakSource {
        weak var source: FrameByteSource?
        init(_ source: FrameByteSource) { self.source = source }
    }
    private final class Cursor {
        let source: FrameByteSource
        var offset: Int64 = 0
        init(_ source: FrameByteSource) { self.source = source }
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var sources: [UInt: WeakSource] = [:]
    private nonisolated(unsafe) static var next: UInt = 0
    private let key: UInt
    private let lengthProvider: @Sendable () -> Int64
    private var length:Int64 { lengthProvider() }
    private let read: @Sendable (Int64, Int) throws -> Data

    public init(lengthProvider: @escaping @Sendable () -> Int64, read: @escaping @Sendable (Int64, Int) throws -> Data) {
        self.lengthProvider = lengthProvider
        self.read = read
        key = Self.lock.withLock {
            Self.next += 1
            return Self.next
        }
        Self.lock.withLock { Self.sources[key] = WeakSource(self) }
    }

    deinit {
        Self.lock.withLock { Self.sources[key] = nil }
    }

    public func media() throws -> Media {
        let handle = libvlc_media_new_callbacks({ key, context, size in
            guard let key, let size, let context,
                  let source = FrameByteSource.lock.withLock({
                      FrameByteSource.sources[UInt(bitPattern: key)]?.source
                  }) else { return -1 }
            size.pointee = UInt64(source.length)
            context.pointee = Unmanaged.passRetained(Cursor(source)).toOpaque()
            return 0
        }, { context, buffer, capacity in
            guard let context, let buffer else { return -1 }
            let cursor = Unmanaged<Cursor>.fromOpaque(context).takeUnretainedValue()
            let count = min(capacity, 512 * 1024, Int(cursor.source.length - cursor.offset))
            guard count > 0 else { return 0 }
            guard let data = try? cursor.source.read(cursor.offset, count), data.count == count else { return -1 }
            data.copyBytes(to: buffer, count: count)
            cursor.offset += Int64(count)
            return count
        }, { context, offset in
            guard let context else { return -1 }
            let cursor = Unmanaged<Cursor>.fromOpaque(context).takeUnretainedValue()
            guard offset <= UInt64(cursor.source.length) else { return -1 }
            cursor.offset = Int64(offset)
            return 0
        }, { context in
            if let context { Unmanaged<Cursor>.fromOpaque(context).release() }
        }, UnsafeMutableRawPointer(bitPattern: key))
        guard let handle else { throw VLCError.mediaCreationFailed(source: "Frame") }
        return Media(retaining: handle)
    }
}
