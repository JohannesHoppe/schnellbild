import Foundation
import AVFoundation
import UniformTypeIdentifiers
import VLCFrames

/// A file inside an archive, readable at any offset while it is unpacked:
/// the players stream videos from archives through it, nothing is written
/// to disk. One background thread unpacks the entry front to back into
/// chunks of 1 MB, kept in memory within a budget. A read ahead of the
/// unpacking waits for it; a read behind what is still in memory unpacks
/// the entry again from its start (archive formats can't jump inside a
/// packed file). Chunks the player has read are kept longer than chunks
/// only passed on the way (an MP4's index at its end, then its start).
/// Released without `close()`, it stops the unpacking all the same: the
/// unpacking thread holds only `ArchiveEntryUnpacking`, not this.
final class ArchiveEntryStream: ArchiveBytes, @unchecked Sendable {
    private let unpacking: ArchiveEntryUnpacking
    var size: Int64 { unpacking.size }
    var chunkSize: Int { unpacking.chunkSize }
    var passCount: Int { unpacking.passCount }
    static let defaultChunkSize = 1 << 20

    init(size: Int64, reader: ArchiveReader, path: String, password: String?, solid: Bool = false,
         chunkSize: Int = defaultChunkSize, unreadLimit: Int = 48, readLimit: Int = 96) {
        unpacking = ArchiveEntryUnpacking(size: size, reader: reader, path: path, password: password, solid: solid,
                                          chunkSize: chunkSize, unreadLimit: unreadLimit, readLimit: readLimit)
    }

    deinit { unpacking.close() }

    /// Up to `count` bytes from `offset`; empty at the end. Blocks until
    /// they are unpacked; throws when the entry can't be unpacked so far.
    /// `abandoned`: the reader no longer wants it (a cancelled request): it
    /// stops waiting and no longer steers the unpacking.
    func read(at offset: Int64, count: Int) throws -> Data { try read(at: offset, count: count, abandoned: { false }) }
    func read(at offset: Int64, count: Int, abandoned: @escaping () -> Bool) throws -> Data {
        try unpacking.read(at: offset, count: count, abandoned: abandoned)
    }

    /// Readers waiting check again whether they are still wanted.
    func wakeReaders() { unpacking.wakeReaders() }

    func close() { unpacking.close() }
}

/// The unpacking behind an `ArchiveEntryStream`: its chunks, its passes
/// and their thread.
final class ArchiveEntryUnpacking: @unchecked Sendable {
    let size: Int64
    private let reader: ArchiveReader
    private let path: String
    private let password: String?
    /// Reaching the entry unpacks those before it (`readEntry`'s `solid`).
    private let solid: Bool

    let chunkSize: Int
    /// Chunks unpacked but not read yet (read-ahead, or passed on the way).
    private let unreadLimit: Int
    /// Chunks the player has read.
    private let readLimit: Int

    private let condition = NSCondition()
    private var chunks: [Int: Data] = [:]
    private var unreadOrder: [Int] = []
    private var readOrder: [Int] = []
    /// The chunk the unpacking is at, the one asked for last (the reader's
    /// place, which the read-ahead follows), and the run.
    private var producing = 0
    private var wanted = 0
    /// The chunks readers are waiting for.
    private var waiters: [Int] = []
    /// Where the readers are (the chunk each read last, a few readers): the
    /// chunks just after each are kept while the unpacking serves another
    /// reader further on, so two readers taking turns (AVFoundation asks
    /// for several ranges at once) don't unpack from the start each turn.
    private var places: [Int] = []
    private static let placesKept = 4
    /// How many passes unpacked the entry from its start.
    private var passes = 0
    var passCount: Int { condition.lock(); defer { condition.unlock() }; return passes }
    private var run = 0
    private var running = false
    private var failure: ArchiveError?
    /// A pass that ended without error delivered this many chunks: the
    /// entry is shorter than its stated size, nothing further comes.
    private var endedAt: Int?
    private var closed = false

    init(size: Int64, reader: ArchiveReader, path: String, password: String?, solid: Bool,
         chunkSize: Int, unreadLimit: Int, readLimit: Int) {
        self.solid = solid
        self.chunkSize = chunkSize
        self.unreadLimit = max(unreadLimit, 2)
        self.readLimit = max(readLimit, 1)
        self.size = size
        self.reader = reader
        self.path = path
        self.password = password
    }

    func read(at offset: Int64, count: Int, abandoned: @escaping () -> Bool) throws -> Data {
        guard offset >= 0, offset < size, count > 0 else { return Data() }
        // (no overflow for a size near Int64.max, as an archive may state)
        let end = Int64(count) >= size - offset ? size : offset + Int64(count)
        var result = Data(capacity: Int(end - offset))
        var position = offset
        while position < end {
            let index = Int(position / Int64(chunkSize))
            let chunk = try self.chunk(index, abandoned: abandoned)
            let start = Int(position - Int64(index) * Int64(chunkSize))
            let take = min(chunk.count - start, Int(end - position))
            guard take > 0 else {
                // The entry ends before its stated size: what there is, and
                // past it an error (an empty answer would read as its end)
                if result.isEmpty { throw ArchiveError.incomplete }
                break
            }
            result.append(chunk[chunk.startIndex + start ..< chunk.startIndex + start + take])
            position += Int64(take)
        }
        return result
    }

    func wakeReaders() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    func close() {
        condition.lock()
        closed = true
        // What it holds goes now (VLC may keep the stream object until later)
        chunks.removeAll()
        unreadOrder.removeAll()
        readOrder.removeAll()
        run += 1   // the running pass stops
        condition.broadcast()
        condition.unlock()
    }

    private func chunk(_ index: Int, abandoned: () -> Bool) throws -> Data {
        condition.lock()
        var waiting = false
        defer {
            if waiting, let i = waiters.firstIndex(of: index) { waiters.remove(at: i) }
            condition.unlock()
        }
        while true {
            // (a reader given up no longer holds the unpacking back or on)
            if closed || abandoned() { throw ArchiveError.notFound }
            if let found = chunks[index] {
                markRead(index)
                return found
            }
            // The failed pass didn't get this far; what it got past is unpacked again
            if let failure, !running, index >= producing { throw failure }
            if let endedAt, !running, index >= endedAt { throw ArchiveError.incomplete }
            // Behind the unpacking and no longer in memory: from the start
            if !running || index < producing {
                wanted = index
                start()
                condition.broadcast()
            }
            // The unpacking may wait for a reader: told once per read, so
            // readers waiting at once don't keep waking each other
            if !waiting {
                waiting = true
                waiters.append(index)
                condition.broadcast()
            }
            condition.wait()
        }
    }

    private func markRead(_ index: Int) {
        // The reader's place: the read-ahead follows it
        if wanted != index { wanted = index; condition.broadcast() }
        // A reader reading on moves its own place
        places.removeAll { $0 <= index && index - $0 <= 2 }
        places.append(index)
        if places.count > Self.placesKept { places.removeFirst() }
        if let i = unreadOrder.firstIndex(of: index) { unreadOrder.remove(at: i) }
        if let i = readOrder.firstIndex(of: index) { readOrder.remove(at: i) }
        readOrder.append(index)
        while readOrder.count > readLimit { chunks[readOrder.removeFirst()] = nil }
    }

    /// Just after where a reader is: its next reads.
    private func awaited(_ index: Int) -> Bool {
        let ahead = max(unreadLimit / 2, 1)
        return places.contains { index > $0 && index <= $0 + ahead }
    }

    /// A new pass from the entry's start. Called with the lock held.
    private func start() {
        run += 1
        passes += 1
        let myRun = run
        running = true
        failure = nil
        endedAt = nil
        producing = 0
        let thread = Thread { [weak self] in self?.unpack(run: myRun) }
        thread.qualityOfService = .userInitiated
        thread.name = "archive stream"
        thread.start()
    }

    private func unpack(run myRun: Int) {
        let chunkSize = self.chunkSize
        var buffer = Data(capacity: chunkSize)
        var index = 0
        var outcome: ArchiveError?
        func current() -> Bool {
            condition.lock(); defer { condition.unlock() }
            return run == myRun
        }
        func store(_ data: Data, _ i: Int) -> Bool {
            condition.lock(); defer { condition.unlock() }
            guard run == myRun else { return false }
            if chunks[i] == nil {
                chunks[i] = data
                unreadOrder.append(i)
                // The oldest passed-on chunks go first; the one asked for
                // and those the readers are about to read stay
                while unreadOrder.count > unreadLimit,
                      let at = unreadOrder.firstIndex(where: { $0 != wanted && !awaited($0) }) {
                    chunks[unreadOrder.remove(at: at)] = nil
                }
            }
            producing = i + 1
            condition.broadcast()
            // Far enough ahead of the reader: wait (another chunk asked for, or a new pass)
            // (unless a reader waits for a chunk further on)
            while run == myRun, !closed, i >= wanted + unreadLimit / 2, !waiters.contains(where: { $0 > i }) { condition.wait() }
            return run == myRun && !closed
        }
        do {
            outcome = try reader.readEntry(path, password: password, solid: solid, stop: { !current() }) { bytes in
                var rest = bytes[...]
                while !rest.isEmpty {
                    let take = min(chunkSize - buffer.count, rest.count)
                    buffer.append(contentsOf: rest.prefix(take))
                    rest = rest.dropFirst(take)
                    if buffer.count == chunkSize {
                        guard store(buffer, index) else { return false }
                        index += 1
                        buffer = Data(capacity: chunkSize)
                    }
                }
                return true
            }
            // The last, shorter chunk only of an entry read to its end: a
            // pass that failed part way leaves the chunk to a later pass
            // (which stores only chunks not there yet) and reports its error
            if outcome == nil, !buffer.isEmpty { _ = store(buffer, index) }
        } catch let error as ArchiveError {
            outcome = error
        } catch {
            outcome = .unreadable(error.localizedDescription)
        }
        condition.lock()
        if run == myRun {
            running = false
            if let outcome, chunks[wanted] == nil { failure = outcome }
            if outcome == nil { endedAt = producing }
            condition.broadcast()
        }
        condition.unlock()
    }
}

extension ArchiveStore {
    /// A stream of a file inside an archive (a video for the players).
    func stream(of url: URL, chunkSize: Int = ArchiveEntryStream.defaultChunkSize,
                unreadLimit: Int = 48, readLimit: Int = 96) async throws -> ArchiveEntryStream {
        let place = try await place(of: url)
        let archiveURL = place.archive, index = place.index
        guard let listed = index.byPath[place.inner], !listed.isDirectory,
              // A hard link or file copy reads its source's data
              let item = listed.source.map({ index.byPath[$0] }) ?? listed, !item.isDirectory,
              let reader = index.reader ?? Self.reader(for: archiveURL) else { throw ArchiveError.notFound }
        // A size the archive doesn't state: counted by unpacking it once
        // (stopped when the video is left), on a dispatch thread: it waits
        // on the disk the whole entry long
        var size = item.size
        if size < 0 {
            let stop = WalkStop()
            let password = index.password, path = item.path, solid = index.solid
            size = try await withTaskCancellationHandler {
                try await Blocking.run { try Self.unpackedSize(reader, path: path, password: password, solid: solid, stop: { stop.isSet }) }
            } onCancel: { stop.set() }
            try Task.checkCancellation()
        }
        return ArchiveEntryStream(size: size, reader: reader, path: item.path, password: index.password, solid: index.solid,
                                  chunkSize: chunkSize, unreadLimit: unreadLimit, readLimit: readLimit)
    }
}

extension ArchiveStore {
    /// How many bytes an entry unpacks to; `stop` ends the count early
    /// (`CancellationError`).
    nonisolated static func unpackedSize(_ reader: ArchiveReader, path: String, password: String?, solid: Bool = false,
                                         stop: @escaping () -> Bool = { false }) throws -> Int64 {
        var count: Int64 = 0
        let outcome = try reader.readEntry(path, password: password, solid: solid, stop: stop) { bytes in
            count += Int64(bytes.count)
            return !stop()
        }
        if stop() { throw CancellationError() }
        if let outcome { throw outcome }
        return count
    }
}

/// Feeds AVKit from an `ArchiveEntryStream`: the asset's URL has a scheme
/// of its own, so AVFoundation asks this delegate for every byte range.
final class ArchiveResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "schnellbild-archive"
    let stream: ArchiveEntryStream
    private let contentType: String
    /// Where the asset's requests arrive.
    let queue = DispatchQueue(label: "archive resource loader")
    /// Where they are served: several at once (AVFoundation asks for the
    /// start and the end of an MP4 together), but a few only. Each waits
    /// until the stream has unpacked its bytes; one system thread per
    /// request would leave the app without threads when AVFoundation asks
    /// for many ranges (a cancelled request stops waiting and makes room).
    private let work: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "archive resource loader work"
        queue.maxConcurrentOperationCount = 6
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(stream: ArchiveEntryStream, fileName: String) {
        self.stream = stream
        contentType = UTType(filenameExtension: (DownloadName.finalName(of: fileName) as NSString).pathExtension)?.identifier ?? UTType.mpeg4Movie.identifier
    }

    /// An asset reading through this loader; a reference movie in the
    /// archive (one that names other files or addresses) plays nothing.
    func makeAsset(fileName: String) -> AVURLAsset {
        let name = fileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video"
        let asset = AVURLAsset(url: URL(string: "\(Self.scheme)://stream/\(UUID().uuidString)/\(name)")!,
                               options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        work.addOperation { self.serve(loadingRequest) }
        return true
    }

    /// A request AVFoundation gave up (the user skimmed on): its read stops waiting.
    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        stream.wakeReaders()
    }

    private func serve(_ request: AVAssetResourceLoadingRequest) {
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = stream.size
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { request.finishLoading(); return }
        var offset = data.currentOffset
        let size = stream.size
        let length = Int64(data.requestedLength)
        // (no overflow for a size near Int64.max)
        let end = data.requestsAllDataToEndOfResource || data.requestedOffset >= size || length >= size - data.requestedOffset
            ? size : data.requestedOffset + length
        do {
            while offset < end, !request.isCancelled {
                let chunk = try stream.read(at: offset, count: Int(min(Int64(stream.chunkSize), end - offset)),
                                            abandoned: { request.isCancelled })
                guard !chunk.isEmpty else { break }
                data.respond(with: chunk)
                offset += Int64(chunk.count)
            }
            if !request.isCancelled { request.finishLoading() }
        } catch {
            if !request.isCancelled { request.finishLoading(with: error) }
        }
    }
}

/// Feeds VLCKit from an `ArchiveEntryStream` (`VLCMedia(stream:)`): VLC
/// reads it in turn and seeks by setting the file offset property. A new
/// one for every opening (VLCKit can't open a closed stream again).
final class ArchiveInputStream: InputStream {
    private let source: ArchiveEntryStream
    private var offset: Int64 = 0
    private var status: Stream.Status = .notOpen

    init(_ source: ArchiveEntryStream) {
        self.source = source
        super.init(data: Data())
    }

    override func open() { status = .open }
    override func close() { status = .closed }
    override var streamStatus: Stream.Status { status }
    override var streamError: Error? { nil }
    override var hasBytesAvailable: Bool { offset < source.size }

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        guard let data = try? source.read(at: offset, count: len) else { status = .error; return -1 }
        data.copyBytes(to: buffer, count: data.count)
        offset += Int64(data.count)
        if data.isEmpty { status = .atEnd }
        return data.count
    }

    override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, length len: UnsafeMutablePointer<Int>) -> Bool {
        false
    }

    override func property(forKey key: Stream.PropertyKey) -> Any? {
        key == .fileCurrentOffsetKey ? NSNumber(value: offset) : nil
    }

    override func setProperty(_ property: Any?, forKey key: Stream.PropertyKey) -> Bool {
        guard key == .fileCurrentOffsetKey, let value = property as? NSNumber else { return false }
        offset = min(max(value.int64Value, 0), source.size)
        if status == .atEnd, offset < source.size { status = .open }
        return true
    }

    override func schedule(in aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    override func remove(from aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
}
