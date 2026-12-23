import AVFoundation
import CoreMedia
import Foundation
import MediaExtension
import OSLog

// Schnellbild's media extension: format readers for macOS's own media
// pipeline, Matroska (MKV) and MPEG transport streams (AVCHD: `.mts`,
// `.m2ts`), with H.264 or HEVC video. The reader says which frames there are
// and when; macOS decodes them (VideoToolbox) and makes the picture, for
// Quick Look thumbnails (Finder, Schnellbild's grid on macOS 26) and for
// playing in AVKit. Other codecs and audio aren't offered: such files fail
// here and Schnellbild's other paths (its Quick Look extension, VLC) take
// them. Runs sandboxed in its own process; it only reads the file macOS
// hands it.

let log = Logger(subsystem: "art.haushoppe.schnellbild.formats", category: "reader")

/// The factory macOS creates; one reader per file, by its extension.
final class FormatReaderFactory: NSObject, MEFormatReaderExtension {
    required override init() { super.init() }

    func formatReader(with primaryByteSource: MEByteSource, options: MEFormatReaderInstantiationOptions?) throws -> any MEFormatReader {
        let ext = (primaryByteSource.fileName as NSString).pathExtension.lowercased()
        return VideoFormatReader(source: primaryByteSource, container: ["mts", "m2ts"].contains(ext) ? .transportStream : .matroska)
    }
}

/// The byte source, read synchronously on the reader's own queue (macOS
/// answers its reads on its own threads).
final class ByteSourceReader: ByteReading, @unchecked Sendable {
    let source: MEByteSource
    var length: Int64 { source.fileLength }

    init(_ source: MEByteSource) { self.source = source }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, offset < source.fileLength, count > 0 else { return Data() }
        let wanted = Int(min(Int64(count), source.fileLength - offset))
        let done = DispatchSemaphore(value: 0)
        var result: Result<Data, Error> = .success(Data())
        source.read(length: wanted, from: offset) { data, error in
            result = data.map { .success($0) } ?? .failure(error ?? MEError(.parsingFailure))
            done.signal()
        }
        done.wait()
        return try result.get()
    }
}

/// One frame as the track reader steps through them. `offset` / `length`
/// are where its data lies: in one piece (Matroska), or spread over the
/// packets in that range (transport streams).
struct IndexedFrame: Sendable {
    let offset: Int64
    let length: Int
    let time: Int64             // presentation time, in the track's timescale
    let decodeTime: Int64?      // nil: worked out from the reordering
    let keyframe: Bool
    /// A transport stream's frame: its stream bytes in its first packet
    /// before it, and how many are its own (`TransportIndex.Frame`).
    var skip = 0
    var size = Int.max
}

/// What a container gives a video track: its frames a part (Matroska
/// cluster, a transport stream's chunk) at a time, the part for a time, and
/// for spread-out frames their data.
struct VideoTrackSource: Sendable {
    let id: CMPersistentTrackID
    let format: CMVideoFormatDescription
    let timescale: CMTimeScale
    let frameDuration: Int64
    let duration: Int64
    let partCount: Int
    let frames: @Sendable (Int) -> [IndexedFrame]?
    let part: @Sendable (Int64) -> Int
    /// The frame's data ready for the decoder, for frames not in one piece; nil: macOS reads them itself.
    let sampleData: (@Sendable (IndexedFrame) throws -> Data)?
}

/// One file: its index, made once, off the caller's thread.
final class VideoFormatReader: NSObject, MEFormatReader, @unchecked Sendable {
    enum Container { case matroska, transportStream }
    private let source: MEByteSource
    private let container: Container
    private let queue = DispatchQueue(label: "art.haushoppe.schnellbild.formats.reader")
    private var loaded: Result<(duration: CMTime, tracks: [VideoTrackReader]), Error>?

    init(source: MEByteSource, container: Container) {
        self.source = source
        self.container = container
    }

    private func load(_ done: @escaping (Result<(duration: CMTime, tracks: [VideoTrackReader]), Error>) -> Void) {
        queue.async { [self] in
            if loaded == nil {
                loaded = Result {
                    let reader = ByteSourceReader(source)
                    let (duration, sources) = container == .matroska ? try Self.matroska(reader) : try Self.transportStream(reader)
                    let tracks = sources.map { VideoTrackReader(source: $0, byteSource: source, queue: queue) }
                    guard !tracks.isEmpty else { throw MEError(.unsupportedFeature) }
                    return (duration, tracks)
                }
                if case .failure(let error) = loaded! { log.info("\(self.source.fileName, privacy: .private): \(String(describing: error), privacy: .public)") }
            }
            done(loaded!)
        }
    }

    func loadFileInfo(completionHandler: @escaping (MEFileInfo?, (any Error)?) -> Void) {
        load { result in
            switch result {
            case .success(let file):
                let info = MEFileInfo()
                info.duration = file.duration
                completionHandler(info, nil)
            case .failure(let error): completionHandler(nil, error)
            }
        }
    }

    func loadMetadata(completionHandler: @escaping ([AVMetadataItem]?, (any Error)?) -> Void) {
        completionHandler([], nil)
    }

    func loadTrackReaders(completionHandler: @escaping ([any METrackReader]?, (any Error)?) -> Void) {
        load { result in
            switch result {
            case .success(let file): completionHandler(file.tracks, nil)
            case .failure(let error): completionHandler(nil, error)
            }
        }
    }

    // MARK: Containers

    /// Matroska: each H.264 / HEVC video track, its frames cluster by cluster.
    static func matroska(_ reader: ByteReading) throws -> (CMTime, [VideoTrackSource]) {
        let index = try MatroskaIndex(reader)
        let timescale = CMTimeScale(index.timescale)
        var numbers = Set<UInt64>()
        let sources = index.tracks.compactMap { track -> VideoTrackSource? in
            // (frames compressed in the file, e.g. header stripping, would decode to nothing)
            // (a crop that takes the whole frame or more: FFmpeg's reader refuses the track as invalid)
            guard track.type == 1, track.width > 0, track.height > 0, !track.codecPrivate.isEmpty, !track.encoded,
                  track.croppedSize != nil else { return nil }
            // Its number is its track ID: 0 (CoreMedia's invalid ID), one
            // beyond Int32 or one taken already is no track of its own
            guard (1...UInt64(Int32.max)).contains(track.number), numbers.insert(track.number).inserted else { return nil }
            let codec: CMVideoCodecType, atom: String
            switch track.codecID {
            case "V_MPEG4/ISO/AVC": (codec, atom) = (kCMVideoCodecType_H264, "avcC")
            case "V_MPEGH/ISO/HEVC": (codec, atom) = (kCMVideoCodecType_HEVC, "hvcC")
            default: return nil
            }
            var extensions: [CFString: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atom: track.codecPrivate as CFData]]
            if let aspect = pixelAspectRatio(of: track, hevc: codec == kCMVideoCodecType_HEVC) {
                extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                    kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: aspect.horizontal,
                    kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: aspect.vertical,
                ]
            }
            // PixelCrop*: the part of the encoded frame shown
            if let aperture = MatroskaIndex.cleanAperture(of: track) {
                extensions[kCMFormatDescriptionExtension_CleanAperture] = [
                    kCMFormatDescriptionKey_CleanApertureWidth: aperture.width,
                    kCMFormatDescriptionKey_CleanApertureHeight: aperture.height,
                    kCMFormatDescriptionKey_CleanApertureHorizontalOffset: aperture.horizontalOffset,
                    kCMFormatDescriptionKey_CleanApertureVerticalOffset: aperture.verticalOffset,
                ]
            }
            var format: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreate(allocator: nil, codecType: codec, width: Int32(clamping: track.width),
                                                 height: Int32(clamping: track.height), extensions: extensions as CFDictionary,
                                                 formatDescriptionOut: &format) == noErr, let format else { return nil }
            let number = track.number
            // Times in CoreMedia ticks (`MatroskaIndex.timescale`), exact for any TimestampScale
            let source = VideoTrackSource(
                id: CMPersistentTrackID(number), format: format, timescale: timescale,
                frameDuration: index.frameTicks(of: track),
                duration: index.ticks(index.durationUnits), partCount: index.clusters.count,
                frames: { cluster in
                    (try? index.frames(inCluster: cluster, track: number))?.map {
                        IndexedFrame(offset: $0.offset, length: $0.length, time: index.ticks($0.time), decodeTime: nil, keyframe: $0.keyframe)
                    }
                },
                part: { index.cluster(at: index.units(ofTicks: $0)) },
                sampleData: nil)
            // A track without a frame near the start isn't offered
            return index.hasFrames(track: number) ? source : nil
        }
        return (CMTime(seconds: index.durationSeconds, preferredTimescale: 1000), sources)
    }

    /// A Matroska track's pixel shape: its DisplayWidth / DisplayHeight
    /// where they make one, else the sample aspect ratio its SPS states
    /// (read by CoreMedia from the parameter sets in its avcC / hvcC record,
    /// as for a transport stream); nil for square pixels.
    static func pixelAspectRatio(of track: MatroskaIndex.Track, hevc: Bool) -> (horizontal: Int, vertical: Int)? {
        if let display = MatroskaIndex.pixelAspectRatio(of: track) { return display }
        guard let sets = MatroskaIndex.parameterSets(in: track.codecPrivate, hevc: hevc),
              let format = makeFormat(sets, codec: hevc ? .hevc : .h264),
              let aspect = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio) as? [CFString: Any],
              let h = (aspect[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing] as? NSNumber)?.intValue,
              let v = (aspect[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing] as? NSNumber)?.intValue,
              h > 0, v > 0, h != v else { return nil }
        return (h, v)
    }

    /// A transport stream: its video stream, chunk by chunk; each frame
    /// gathered from its packets and handed over length-prefixed.
    static func transportStream(_ reader: ByteReading) throws -> (CMTime, [VideoTrackSource]) {
        let index = try TransportIndex(reader)
        // The parameter sets, from the first frame that starts a picture
        var sets: [[UInt8]]?
        search: for chunk in 0..<min(index.chunkCount, 8) {
            for frame in try index.frames(inChunk: chunk) where frame.keyframe {
                if let found = TransportIndex.parameterSets(try index.annexB(of: frame), codec: index.codec) { sets = found; break search }
            }
        }
        guard let sets, let format = makeFormat(sets, codec: index.codec) else { throw MEError(.unsupportedFeature) }
        let codec = index.codec
        let source = VideoTrackSource(
            id: CMPersistentTrackID(clamping: index.videoPID), format: format,
            timescale: CMTimeScale(TransportIndex.timescale), frameDuration: index.frameDuration,
            duration: index.duration, partCount: index.chunkCount,
            frames: { chunk in
                (try? index.frames(inChunk: chunk))?.map {
                    IndexedFrame(offset: $0.offset, length: $0.length, time: $0.time, decodeTime: $0.decodeTime, keyframe: $0.keyframe,
                                 skip: $0.skip, size: $0.size)
                }
            },
            part: { index.chunk(at: $0) },
            sampleData: { frame in
                let data = TransportIndex.lengthPrefixed(
                    try index.annexB(of: TransportIndex.Frame(offset: frame.offset, length: frame.length, time: frame.time,
                                                              decodeTime: frame.decodeTime ?? frame.time, keyframe: frame.keyframe,
                                                              skip: frame.skip, size: frame.size)),
                    codec: codec)
                guard !data.isEmpty else { throw MEError(.noSamples) }
                return data
            })
        return (CMTime(value: index.duration, timescale: CMTimeScale(TransportIndex.timescale)), [source])
    }

    /// A format description from the stream's parameter sets.
    static func makeFormat(_ sets: [[UInt8]], codec: TransportIndex.Codec) -> CMVideoFormatDescription? {
        let buffers = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            buffer.initialize(from: set, count: set.count)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        var format: CMFormatDescription?
        let status = codec == .h264
            ? CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count,
                                                                  parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                  nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            : CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count,
                                                                  parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                  nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        return status == noErr ? format : nil
    }
}

/// One video track. Its frames are looked up part by part as macOS steps
/// through them, so a thumbnail of a long film reads only the parts around
/// the picture. A part read again can have other frames than before, or none
/// (the file changed in place), so an index is held to the list it is used on.
final class VideoTrackReader: NSObject, METrackReader, @unchecked Sendable {
    let source: VideoTrackSource
    let byteSource: MEByteSource
    let queue: DispatchQueue
    var timescale: CMTimeScale { source.timescale }

    /// One part's frames: decode order, the presentation order, and decode
    /// times (given, or the presentation times in order held back by the
    /// largest reordering, so no frame is decoded after it is shown).
    struct PartFrames {
        let frames: [IndexedFrame]
        let presentation: [Int]
        let positionInPresentation: [Int]
        let decodeTimes: [Int64]
    }
    private var cache: [Int: PartFrames] = [:]
    private let lock = NSLock()

    init(source: VideoTrackSource, byteSource: MEByteSource, queue: DispatchQueue) {
        self.source = source
        self.byteSource = byteSource
        self.queue = queue
    }

    /// The frames of a part, read on first use; nil if it can't be read.
    func frames(inPart part: Int) -> PartFrames? {
        if let known = lock.withLock({ cache[part] }) { return known }
        guard part >= 0, part < source.partCount, let frames = source.frames(part) else { return nil }
        let order = frames.indices.sorted { frames[$0].time < frames[$1].time }
        var position = Array(repeating: 0, count: frames.count)
        for (i, frame) in order.enumerated() { position[frame] = i }
        let decodeTimes: [Int64]
        if frames.allSatisfy({ $0.decodeTime != nil }) {
            decodeTimes = frames.map { $0.decodeTime! }
        } else {
            let sorted = order.map { frames[$0].time }
            var delay: Int64 = 0
            for (i, frame) in frames.enumerated() { delay = max(delay, sorted[i].saturatingSubtract(frame.time)) }
            decodeTimes = sorted.map { $0.saturatingSubtract(delay) }
        }
        let result = PartFrames(frames: frames, presentation: order, positionInPresentation: position, decodeTimes: decodeTimes)
        lock.withLock {
            if cache.count > 64 { cache.removeAll() }
            cache[part] = result
        }
        return result
    }

    /// The nearest part from `part` on (by `step`) that holds frames.
    func part(from part: Int, step: Int) -> Int? {
        var p = part
        while p >= 0, p < source.partCount {
            if let frames = frames(inPart: p), !frames.frames.isEmpty { return p }
            p += step
        }
        return nil
    }

    func firstPart() -> Int? { part(from: 0, step: 1) }

    /// A time in the track's ticks: ±∞ (also a sum or a conversion that
    /// overflowed to it) as the furthest time either way, not as 0.
    func ticks(_ time: CMTime) -> Int64 {
        if time.isPositiveInfinity { return .max }
        if time.isNegativeInfinity { return .min }
        guard time.isNumeric else { return 0 }
        let converted = CMTimeConvertScale(time, timescale: timescale, method: .default)
        if converted.isPositiveInfinity { return .max }
        if converted.isNegativeInfinity { return .min }
        return converted.value
    }

    /// The presentation time of the last frame shown (the last part with frames).
    func lastFrameTime() -> Int64? {
        guard let part = part(from: source.partCount - 1, step: -1), let frames = frames(inPart: part) else { return nil }
        return frames.frames.map(\.time).max()
    }

    func loadTrackInfo(completionHandler: @escaping (METrackInfo?, (any Error)?) -> Void) {
        let info = METrackInfo(__mediaType: kCMMediaType_Video, trackID: source.id, formatDescriptions: [source.format])
        info.naturalSize = CMVideoFormatDescriptionGetPresentationDimensions(source.format, usePixelAspectRatio: true, useCleanAperture: true)
        info.naturalTimescale = timescale
        info.nominalFrameRate = Float32(Double(timescale) / Double(source.frameDuration))
        info.requiresFrameReordering = true
        completionHandler(info, nil)
    }

    /// A cursor on the frame, or the error when its part can't be read
    /// (again): macOS gets one or the other, never neither.
    private func answer(_ completionHandler: ((any MESampleCursor)?, (any Error)?) -> Void, part: Int, index: Int) {
        guard let cursor = VideoCursor(track: self, part: part, index: index) else { return completionHandler(nil, MEError(.noSamples)) }
        completionHandler(cursor, nil)
    }

    func generateSampleCursor(atPresentationTimeStamp presentationTimeStamp: CMTime,
                              completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void) {
        queue.async { [self] in
            // The last frame shown at or before the time; past the end, the last frame
            var target = ticks(presentationTimeStamp)
            // Quick Look asks for its thumbnail at 10 s: a video that ends before
            // (its last frame, not only its stated duration) gives a picture a quarter in.
            // Who asks isn't known here, so any other time past the end gets it too.
            if source.duration > 0, target > source.duration, target != .max, let last = lastFrameTime(), target > last {
                target = source.duration / 4
            }
            guard let part = part(from: source.part(target), step: -1) ?? firstPart(),
                  let frames = frames(inPart: part), !frames.frames.isEmpty else { return completionHandler(nil, MEError(.noSamples)) }
            var position = 0
            for (i, frame) in frames.presentation.enumerated() where frames.frames[frame].time <= target { position = i }
            answer(completionHandler, part: part, index: frames.presentation[position])
        }
    }

    func generateSampleCursorAtFirstSampleInDecodeOrder(completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void) {
        queue.async { [self] in
            guard let part = firstPart() else { return completionHandler(nil, MEError(.noSamples)) }
            answer(completionHandler, part: part, index: 0)
        }
    }

    func generateSampleCursorAtLastSampleInDecodeOrder(completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void) {
        queue.async { [self] in
            guard let part = part(from: source.partCount - 1, step: -1), let frames = frames(inPart: part) else {
                return completionHandler(nil, MEError(.noSamples))
            }
            answer(completionHandler, part: part, index: frames.frames.count - 1)
        }
    }
}

/// A position on one frame (a part and the frame's place in it, decode
/// order). macOS steps it, and reads the frame's bytes itself where they lie
/// in one piece (`sampleLocation`), else takes them from
/// `loadSampleBufferContainingSamples`. Steps and seeks run on the track's
/// queue; macOS reads the getters from its own threads, so the position is
/// one value behind a lock, worked out in a copy and stored whole.
final class VideoCursor: NSObject, MESampleCursor, @unchecked Sendable {
    /// The part, its frames and the frame's index in them (always in range).
    struct Position {
        var part: Int
        var index: Int
        var frames: VideoTrackReader.PartFrames
        var frame: IndexedFrame { frames.frames[index] }
    }

    let track: VideoTrackReader
    private let lock = NSLock()
    private var stored: Position
    private var position: Position {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    init?(track: VideoTrackReader, part: Int, index: Int) {
        guard let frames = track.frames(inPart: part), frames.frames.indices.contains(index) else { return nil }
        self.track = track
        stored = Position(part: part, index: index, frames: frames)
    }

    private init(copying other: VideoCursor) {
        track = other.track
        stored = other.position
    }

    func copy(with zone: NSZone? = nil) -> Any { VideoCursor(copying: self) }

    private func time(_ value: Int64) -> CMTime { CMTime(value: value, timescale: track.timescale) }
    private func presentationTime(_ p: Position) -> CMTime { time(p.frame.time) }
    private func decodeTime(_ p: Position) -> CMTime { time(p.frames.decodeTimes[p.index]) }

    var presentationTimeStamp: CMTime { presentationTime(position) }
    var decodeTimeStamp: CMTime { decodeTime(position) }
    var currentSampleDuration: CMTime { time(track.source.frameDuration) }
    var currentSampleFormatDescription: CMFormatDescription? { track.source.format }

    var syncInfo: AVSampleCursorSyncInfo {
        AVSampleCursorSyncInfo(sampleIsFullSync: ObjCBool(position.frame.keyframe), sampleIsPartialSync: false, sampleIsDroppable: false)
    }

    func sampleLocation() throws -> MESampleLocation {
        guard track.source.sampleData == nil else { throw MEError(.locationNotAvailable) }
        let frame = position.frame
        return MESampleLocation(byteSource: track.byteSource,
                                sampleLocation: AVSampleCursorStorageRange(offset: frame.offset, length: Int64(frame.length)))
    }

    /// The frames' data gathered by the container, from this frame up to
    /// `endSampleCursor`'s within its part (one frame without one), fewer
    /// where they are large (`TransportIndex.gathered`); an end before this
    /// frame fails with `MEError.noSamples`.
    func loadSampleBufferContainingSamples(to endSampleCursor: (any MESampleCursor)?,
                                           completionHandler: @escaping (CMSampleBuffer?, (any Error)?) -> Void) {
        let now = position
        var last = now.index
        if let end = (endSampleCursor as? VideoCursor)?.position {
            guard end.part > now.part || (end.part == now.part && end.index >= now.index) else {
                return completionHandler(nil, MEError(.noSamples))
            }
            last = end.part == now.part ? end.index : now.frames.frames.count - 1
        }
        let range = TransportIndex.gathered(from: now.index, to: last, count: now.frames.frames.count) { now.frames.frames[$0].length }
        let samples = range.map { index -> (frame: IndexedFrame, timing: CMSampleTimingInfo) in
            var p = now
            p.index = index
            return (p.frame, CMSampleTimingInfo(duration: currentSampleDuration, presentationTimeStamp: presentationTime(p),
                                                decodeTimeStamp: decodeTime(p)))
        }
        let track = track
        track.queue.async {
            do {
                guard let sampleData = track.source.sampleData else { throw MEError(.locationNotAvailable) }
                var data = Data()
                let parts = try samples.map { sample -> (size: Int, keyframe: Bool, timing: CMSampleTimingInfo) in
                    let own = try sampleData(sample.frame)
                    data += own
                    return (own.count, sample.frame.keyframe, sample.timing)
                }
                completionHandler(try Self.sampleBuffer(data, samples: parts, format: track.source.format), nil)
            } catch {
                completionHandler(nil, error)
            }
        }
    }

    /// One sample buffer of the frames, whose data lies in `data` one after
    /// the other, each with its own size, timing and sync.
    static func sampleBuffer(_ data: Data, samples: [(size: Int, keyframe: Bool, timing: CMSampleTimingInfo)],
                             format: CMFormatDescription) throws -> CMSampleBuffer {
        guard !samples.isEmpty, samples.allSatisfy({ $0.size > 0 }) else { throw MEError(.internalFailure) }
        var block: CMBlockBuffer?
        guard !data.isEmpty,
              CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                                                   dataLength: data.count) }) == noErr
        else { throw MEError(.internalFailure) }
        var timings = samples.map(\.timing), sizes = samples.map(\.size)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count,
                                        sampleTimingEntryCount: timings.count, sampleTimingArray: &timings, sampleSizeEntryCount: sizes.count,
                                        sampleSizeArray: &sizes, sampleBufferOut: &sample) == noErr, let sample
        else { throw MEError(.internalFailure) }
        if samples.contains(where: { !$0.keyframe }), let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) == samples.count {
            for (i, item) in samples.enumerated() where !item.keyframe {
                let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, i), to: CFMutableDictionary.self)
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }

    /// Whether a frame before this one in decode order may be shown after
    /// `cursor`'s: one before it in its part, or in the part with frames
    /// before (frames are reordered within a few of each other).
    func samplesWithEarlierDTSsMayHaveLaterPTSs(than cursor: any MESampleCursor) -> Bool {
        let p = position, other = track.ticks(cursor.presentationTimeStamp)
        if p.frames.frames[..<p.index].contains(where: { $0.time > other }) { return true }
        guard let before = track.part(from: p.part - 1, step: -1), let frames = track.frames(inPart: before) else { return false }
        return frames.frames.contains { $0.time > other }
    }

    /// Whether a frame after this one in decode order may be shown before
    /// `cursor`'s: one after it in its part, or in the part with frames after.
    func samplesWithLaterDTSsMayHaveEarlierPTSs(than cursor: any MESampleCursor) -> Bool {
        let p = position, other = track.ticks(cursor.presentationTimeStamp)
        if p.frames.frames[(p.index + 1)...].contains(where: { $0.time < other }) { return true }
        guard let after = track.part(from: p.part + 1, step: 1), let frames = track.frames(inPart: after) else { return false }
        return frames.frames.contains { $0.time < other }
    }

    /// Moves `p` to another part's frames (the next one with frames that
    /// way); its index is left for the caller to set.
    private func move(_ p: inout Position, toPart target: Int, step: Int) -> Bool {
        guard let found = track.part(from: target, step: step), let newFrames = track.frames(inPart: found),
              !newFrames.frames.isEmpty else { return false }
        p.part = found
        p.frames = newFrames
        return true
    }

    func stepInDecodeOrder(by stepCount: Int64, completionHandler: @escaping (Int64, (any Error)?) -> Void) {
        track.queue.async { [self] in
            var p = position
            var left = stepCount, done: Int64 = 0
            while left != 0 {
                if left > 0 {
                    if p.index + 1 < p.frames.frames.count { p.index += 1 }
                    else if move(&p, toPart: p.part + 1, step: 1) { p.index = 0 }
                    else { break }
                    left -= 1; done += 1
                } else {
                    if p.index > 0 { p.index -= 1 }
                    else if move(&p, toPart: p.part - 1, step: -1) { p.index = p.frames.frames.count - 1 }
                    else { break }
                    left += 1; done -= 1
                }
            }
            position = p
            completionHandler(done, nil)
        }
    }

    func stepInPresentationOrder(by stepCount: Int64, completionHandler: @escaping (Int64, (any Error)?) -> Void) {
        track.queue.async { [self] in
            var p = position
            var left = stepCount, done: Int64 = 0
            var shown = p.frames.positionInPresentation[p.index]
            while left != 0 {
                if left > 0 {
                    if shown + 1 < p.frames.presentation.count { shown += 1 }
                    else if move(&p, toPart: p.part + 1, step: 1) { shown = 0 }
                    else { break }
                    left -= 1; done += 1
                } else {
                    if shown > 0 { shown -= 1 }
                    else if move(&p, toPart: p.part - 1, step: -1) { shown = p.frames.presentation.count - 1 }
                    else { break }
                    left += 1; done -= 1
                }
                p.index = p.frames.presentation[shown]
            }
            position = p
            completionHandler(done, nil)
        }
    }

    /// Moves `p` to the last frame at or before `target` (in decode or
    /// presentation time); pinned when the time lies outside the track.
    private func seek(_ p: inout Position, to target: Int64, byDecodeTime: Bool) -> Bool {
        let first = track.firstPart() ?? 0
        let start = track.part(from: track.source.part(target), step: -1) ?? first
        var moved = p
        guard move(&moved, toPart: start, step: -1) || move(&moved, toPart: first, step: 1) else { return true }
        let times = byDecodeTime ? moved.frames.decodeTimes : moved.frames.presentation.map { moved.frames.frames[$0].time }
        var shown = 0
        for (i, t) in times.enumerated() where t <= target { shown = i }
        moved.index = byDecodeTime ? shown : moved.frames.presentation[shown]
        p = moved
        let pinnedLow = target < (times.first ?? target)
        let lastPart = track.part(from: track.source.partCount - 1, step: -1)
        let pinnedHigh = p.part == lastPart && target > (times.max() ?? target).saturatingAdd(track.source.frameDuration)
        return pinnedLow || pinnedHigh
    }

    func stepByDecodeTime(_ deltaDecodeTime: CMTime, completionHandler: @escaping (CMTime, Bool, (any Error)?) -> Void) {
        track.queue.async { [self] in
            var p = position
            let goal = track.ticks(CMTimeAdd(decodeTime(p), deltaDecodeTime))
            let pinned = seek(&p, to: goal, byDecodeTime: true)
            position = p
            completionHandler(decodeTime(p), pinned, nil)
        }
    }

    func stepByPresentationTime(_ deltaPresentationTime: CMTime, completionHandler: @escaping (CMTime, Bool, (any Error)?) -> Void) {
        track.queue.async { [self] in
            var p = position
            let goal = track.ticks(CMTimeAdd(presentationTime(p), deltaPresentationTime))
            let pinned = seek(&p, to: goal, byDecodeTime: false)
            position = p
            completionHandler(presentationTime(p), pinned, nil)
        }
    }
}
