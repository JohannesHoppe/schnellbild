import Foundation
import CArchives

// An archive inside another archive: read from the outer one's unpacked
// bytes, never from a file. A small one is held in memory whole; a larger one
// streams, and going back in it unpacks the outer entry again from its start.

/// Bytes readable at any offset.
protocol ArchiveBytes: AnyObject {
    var size: Int64 { get }
    /// Up to `count` bytes from `offset`; empty at the end.
    func read(at offset: Int64, count: Int) throws -> Data
}

/// One file of an archive lying inside another archive (its only one, or a
/// volume): an entry of the outer one.
final class ArchivePart: @unchecked Sendable {   // `counted` behind `lock`, the rest never changes
    let name: String
    /// The most held in memory whole. Lowered by tests.
    nonisolated(unsafe) static var wholeLimit: Int64 = 128 << 20

    private let stated: Int64
    private let path: String
    private let reader: ArchiveReader
    private let password: String?
    private let solid: Bool
    private let kept: NSCache<NSString, NSData>
    private let key: NSString
    /// Held while the entry is unpacked whole: a second reader waits for it
    /// and finds it kept.
    private let lock = NSLock()
    private var counted: Int64?

    init?(_ listed: ArchiveItem, in outer: ArchiveStore.Index, kept: NSCache<NSString, NSData>) {
        // A hard link or file copy has its source's data
        guard let reader = outer.reader, let item = listed.source.map({ outer.byPath[$0] }) ?? listed else { return nil }
        name = (listed.path as NSString).lastPathComponent
        stated = item.size
        path = item.path
        self.reader = reader
        password = outer.password
        solid = outer.solid
        self.kept = kept
        key = "\(outer.bytesKey)/\(item.path)" as NSString
    }

    /// Its size: the outer archive's word, else counted by unpacking it once.
    /// `stop`: nobody waits for it any more (`CancellationError`).
    func size(stop: @escaping () -> Bool = { false }) throws -> Int64 {
        if stated >= 0 { return stated }
        if let whole = kept.object(forKey: key) { return Int64(whole.length) }
        lock.lock(); defer { lock.unlock() }
        if let counted { return counted }
        let size = try onOwnThread { [reader, path, password, solid] in try ArchiveStore.unpackedSize(reader, path: path, password: password, solid: solid, stop: stop) }
        counted = size
        return size
    }

    /// Its bytes: from memory, or streamed when there are more than `wholeLimit`.
    func open(stop: @escaping () -> Bool = { false }) throws -> ArchiveBytes {
        let size = try size(stop: stop)
        guard size > Self.wholeLimit else { return Whole(try whole(size, stop: stop)) }
        return ArchiveEntryStream(size: size, reader: reader, path: path, password: password, solid: solid,
                                  unreadLimit: 24, readLimit: 24)
    }

    /// Its first bytes.
    func head(count: Int, stop: @escaping () -> Bool = { false }) throws -> Data { try open(stop: stop).read(at: 0, count: count) }

    /// All of it, or what comes out before its data is damaged or ends: the
    /// archive then lists as one cut short does.
    private func whole(_ size: Int64, stop: @escaping () -> Bool) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if let found = kept.object(forKey: key) { return found as Data }
        let data = try onOwnThread { [reader, path, password, solid] in
            var data = Data()
            data.reserveCapacity(Int(size))
            let failure = try reader.readEntry(path, password: password, solid: solid, stop: stop) { bytes in
                data.append(contentsOf: bytes)
                return Int64(data.count) <= size && !stop()
            }
            if stop() { throw CancellationError() }
            if let failure {
                guard !data.isEmpty, failure != .notFound else { throw failure }
                return data
            }
            // More or less than the outer archive said
            guard Int64(data.count) == size else { throw ArchiveError.unreadable(String(localized: "damaged data")) }
            return data
        }
        kept.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }

    /// Runs `work` on a thread of its own and waits for it. It is asked for
    /// from inside a reader's own calls (UnRAR opening the next volume), and
    /// UnRAR keeps its error state per thread: unpacking the outer archive on
    /// the same thread would overwrite the inner one's.
    private func onOwnThread<Value>(_ work: @escaping () throws -> Value) throws -> Value {
        var result: Result<Value, Error>?
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            result = Result { try work() }
            done.signal()
        }
        thread.qualityOfService = .userInitiated
        thread.name = "archive in archive"
        thread.start()
        done.wait()
        return try result!.get()
    }

    private final class Whole: ArchiveBytes {
        private let data: Data
        init(_ data: Data) { self.data = data }
        var size: Int64 { Int64(data.count) }
        func read(at offset: Int64, count: Int) throws -> Data {
            guard offset >= 0, offset < size, count > 0 else { return Data() }
            let start = data.startIndex + Int(offset)
            return data[start ..< start + min(count, data.endIndex - start)]
        }
    }
}

/// So many at a time, the others in line.
final class Turns: @unchecked Sendable {   // state behind `lock`
    private let lock = NSLock()
    private var free: Int
    private var line: [CheckedContinuation<Void, Never>] = []
    init(_ count: Int) { free = count }

    func take() async {
        await withCheckedContinuation { (turn: CheckedContinuation<Void, Never>) in
            lock.lock()
            guard free > 0 else { line.append(turn); lock.unlock(); return }
            free -= 1
            lock.unlock()
            turn.resume()
        }
    }

    func give() {
        lock.lock()
        let next = line.isEmpty ? nil : line.removeFirst()
        if next == nil { free += 1 }
        lock.unlock()
        next?.resume()
    }
}

private func archiveError(_ error: Error) -> ArchiveError {
    error as? ArchiveError ?? .unreadable(error.localizedDescription)
}

/// The volumes of an archive inside another one as one run of bytes for
/// libarchive's callbacks. One walk's, on its thread; it must outlive the
/// `archive` opened with it.
final class PartsInput {
    /// Why the outer archive didn't give the bytes asked for.
    private(set) var failure: ArchiveError?
    private let parts: [ArchivePart]
    /// Where each part starts, and the end of the last.
    private let starts: [Int64]
    private var position: Int64 = 0
    private var opened: (part: Int, bytes: ArchiveBytes)?
    /// What libarchive reads until it asks for more.
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: PartsInput.block, alignment: 16)
    private static let block = 1 << 20

    init(_ parts: [ArchivePart]) throws {
        self.parts = parts
        var starts: [Int64] = [0]
        for part in parts {
            let (end, over) = starts.last!.addingReportingOverflow(try part.size())
            guard !over else { throw ArchiveError.tooLarge }
            starts.append(end)
        }
        self.starts = starts
    }

    deinit { buffer.deallocate() }

    func open(_ archive: OpaquePointer) -> Int32 {
        sb_archive_read_set_callback_data(archive, Unmanaged.passUnretained(self).toOpaque())
        sb_archive_read_set_read_callback(archive) { _, context, out in
            let input = Unmanaged<PartsInput>.fromOpaque(context!).takeUnretainedValue()
            out?.pointee = UnsafeRawPointer(input.buffer)
            return input.read()
        }
        sb_archive_read_set_skip_callback(archive) { _, context, count in
            Unmanaged<PartsInput>.fromOpaque(context!).takeUnretainedValue().skip(count)
        }
        sb_archive_read_set_seek_callback(archive) { _, context, offset, whence in
            Unmanaged<PartsInput>.fromOpaque(context!).takeUnretainedValue().seek(offset, whence)
        }
        return sb_archive_read_open1(archive)
    }

    private var end: Int64 { starts.last! }

    /// The next bytes into `buffer`; 0 at the end, -1 when they can't be had.
    private func read() -> Int {
        guard position < end, let part = starts.lastIndex(where: { $0 <= position }) else { return 0 }
        do {
            if opened?.part != part { opened = nil; opened = (part, try parts[part].open()) }
            let data = try opened!.bytes.read(at: position - starts[part], count: Self.block)
            // Its data ended before the size the archive around it states
            guard !data.isEmpty else { throw ArchiveError.incomplete }
            data.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: data.count)
            position += Int64(data.count)
            return data.count
        } catch {
            failure = archiveError(error)
            return -1
        }
    }

    private func skip(_ count: Int64) -> Int64 {
        let step = min(max(count, 0), end - position)
        position += step
        return step
    }

    private func seek(_ offset: Int64, _ whence: Int32) -> Int64 {
        let from = whence == SEEK_SET ? 0 : whence == SEEK_CUR ? position : end
        let (to, over) = from.addingReportingOverflow(offset)
        guard !over, to >= 0, to <= end else { return Int64(SB_ARCHIVE_FATAL) }
        position = to
        return to
    }
}

/// The volumes of a RAR inside another archive as the files UnRAR opens by
/// name (`SBRarSource`). One walk's, on its thread; it must outlive the
/// `SBRar` opened with it.
final class PartFiles {
    /// Why the outer archive didn't give the bytes asked for.
    private(set) var failure: ArchiveError?
    private let parts: [ArchivePart]
    private var opened: [Int: ArchiveBytes] = [:]

    init(_ parts: [ArchivePart]) { self.parts = parts }

    var source: SBRarSource {
        SBRarSource(
            context: Unmanaged.passUnretained(self).toOpaque(),
            open: { context, name in
                let files = Unmanaged<PartFiles>.fromOpaque(context!).takeUnretainedValue()
                return files.open(name.map { String(cString: $0) } ?? "")
            },
            size: { context, file in
                Unmanaged<PartFiles>.fromOpaque(context!).takeUnretainedValue().opened[Int(file)]?.size ?? 0
            },
            read: { context, file, offset, out, count in
                Unmanaged<PartFiles>.fromOpaque(context!).takeUnretainedValue().read(Int(file), at: offset, into: out!, count: count)
            },
            close: { context, file in
                Unmanaged<PartFiles>.fromOpaque(context!).takeUnretainedValue().opened[Int(file)] = nil
            })
    }

    private func open(_ path: String) -> Int32 {
        // (names compared ignoring case, as `ArchiveName.allFiles` finds them)
        let name = (path as NSString).lastPathComponent.lowercased()
        guard let file = parts.firstIndex(where: { $0.name.lowercased() == name }) else { return -1 }
        do {
            opened[file] = try parts[file].open()
            return Int32(file)
        } catch {
            failure = archiveError(error)
            return -1
        }
    }

    private func read(_ file: Int, at offset: Int64, into out: UnsafeMutableRawPointer, count: Int) -> Int {
        guard let bytes = opened[file] else { return -1 }
        do {
            let data = try bytes.read(at: offset, count: min(count, 1 << 20))
            data.copyBytes(to: out.assumingMemoryBound(to: UInt8.self), count: data.count)
            return data.count
        } catch {
            failure = archiveError(error)
            return -1
        }
    }
}
