import Foundation
import ImageIO
import UniformTypeIdentifiers

/// How every file someone else made is opened for reading, by the app and
/// its thumbnail extension: only a regular file, opened without waiting and
/// checked on the opened descriptor. A FIFO named like a picture or video
/// would make `open(2)` wait for a writer for ever (and a read after it),
/// a device such as a link to /dev/zero never ends, a folder has no bytes.
/// These calls still wait on the disk (a share that stalls): call them on
/// `Blocking`'s threads in the app, never on Swift's cooperative pool.
public enum RegularFile {
    /// A regular file opened for reading, and its size when opened.
    public struct Opened {
        public let handle: FileHandle
        public let size: UInt64
    }

    /// `url` opened for reading; throws the system's error, or `EFTYPE` for
    /// anything that isn't a regular file (a FIFO, a device, a folder).
    public static func open(_ url: URL) throws -> Opened {
        guard url.isFileURL else { throw POSIXError(.ENOENT) }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EFTYPE) }
        return Opened(handle: handle, size: UInt64(max(0, info.st_size)))
    }

    /// Whether `url` is a regular file the process may open for reading
    /// (the sandbox's answer, not only the permissions').
    public static func canRead(_ url: URL) -> Bool {
        (try? open(url)) != nil
    }

    /// An image source that reads the file through the descriptor opened
    /// and checked here, so ImageIO reads the very file that was checked,
    /// not whatever lies at the path when it opens it again. ImageIO reads
    /// it as it needs (nothing is read in advance); the file's extension
    /// is its type hint. nil when it can't be opened, isn't a regular file
    /// or is larger than `largestBytes`.
    public static func imageSource(_ url: URL, largestBytes: UInt64 = .max, options: [CFString: Any] = [:]) -> CGImageSource? {
        guard let file = try? open(url), file.size <= largestBytes else { return nil }
        let reader = Reader(file.handle)
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, position, count in
                guard let info else { return 0 }
                return Unmanaged<Reader>.fromOpaque(info).takeUnretainedValue().read(into: buffer, at: position, count: count)
            },
            releaseInfo: { info in
                guard let info else { return }
                Unmanaged<Reader>.fromOpaque(info).release()
            })
        let info = Unmanaged.passRetained(reader).toOpaque()
        guard let provider = CGDataProvider(directInfo: info, size: off_t(clamping: file.size), callbacks: &callbacks) else {
            Unmanaged<Reader>.fromOpaque(info).release()
            return nil
        }
        var all = options
        if all[kCGImageSourceTypeIdentifierHint] == nil, let type = UTType(filenameExtension: url.pathExtension) {
            all[kCGImageSourceTypeIdentifierHint] = type.identifier
        }
        return CGImageSourceCreateWithDataProvider(provider, all as CFDictionary)
    }

    /// The opened file a data provider reads from, at any offset (`pread`:
    /// no shared position, so ImageIO may read from several threads).
    private final class Reader: @unchecked Sendable {
        let handle: FileHandle
        init(_ handle: FileHandle) { self.handle = handle }

        func read(into buffer: UnsafeMutableRawPointer, at position: off_t, count: Int) -> Int {
            var done = 0
            while done < count {
                let n = pread(handle.fileDescriptor, buffer + done, count - done, position + off_t(done))
                if n > 0 { done += n } else if n < 0, errno == EINTR { continue } else { break }
            }
            return done
        }
    }

    /// A regular file's first `count` bytes (fewer when it is shorter); nil
    /// when it can't be opened or isn't a regular file.
    public static func head(of url: URL, count: Int) -> Data? {
        guard let file = try? open(url) else { return nil }
        return try? file.handle.read(upToCount: count) ?? Data()
    }
}
