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

    /// An image source that reads the very file opened and checked here.
    /// ImageIO opens it by its path as the source is made (the sandbox of
    /// macOS 15 refuses it a descriptor's "/dev/fd/5"); the file at the path
    /// right after must still be the one checked, else that one is checked
    /// in its turn. ImageIO maps the file and reads only what it is asked
    /// for: a picture's date or size costs its header (from a data provider
    /// it would read the whole file for them). The file's extension is its
    /// type hint. nil when it can't be opened, isn't a regular file or is
    /// larger than `largestBytes`.
    public static func imageSource(_ url: URL, largestBytes: UInt64 = .max, options: [CFString: Any] = [:]) -> CGImageSource? {
        var all = options
        if all[kCGImageSourceTypeIdentifierHint] == nil, let type = UTType(filenameExtension: url.pathExtension) {
            all[kCGImageSourceTypeIdentifierHint] = type.identifier
        }
        // (a file replaced time and again under its name isn't chased for ever)
        for _ in 0..<3 {
            guard let file = try? open(url), file.size <= largestBytes else { return nil }
            let source = CGImageSourceCreateWithURL(url as CFURL, all as CFDictionary)
            var checked = stat(), now = stat()
            guard fstat(file.handle.fileDescriptor, &checked) == 0, stat(url.path, &now) == 0 else { return nil }
            if checked.st_dev == now.st_dev, checked.st_ino == now.st_ino { return source }
        }
        return nil
    }

    /// A regular file's first `count` bytes (fewer when it is shorter); nil
    /// when it can't be opened or isn't a regular file.
    public static func head(of url: URL, count: Int) -> Data? {
        guard let file = try? open(url) else { return nil }
        return try? file.handle.read(upToCount: count) ?? Data()
    }
}
