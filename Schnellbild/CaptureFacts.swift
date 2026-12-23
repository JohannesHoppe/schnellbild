import Foundation
import VLCFrames
import AVFoundation
import ImageIO

// MARK: - When and where, from wherever it is written

/// Where a time or a place was read.
enum MetadataSource: Hashable, Sendable {
    /// The file's own header: EXIF, QuickTime metadata, the MP4 user data.
    case file
    /// The MP4 / QuickTime movie header's creation time (UTC).
    case movieHeader
    /// GoPro's GPMF telemetry track.
    case goPro
    /// A DJI drone's `.SRT` beside the video (its file name).
    case djiLog(String)
    /// An XMP sidecar or a camera's clip XML (its file name).
    case sidecar(String)
    /// XMP inside the file.
    case embeddedXMP
    /// A GPX track in the same folder (its file name).
    case gpxTrack(String)

    /// What the Inspector says about a place from here.
    var placeText: String {
        switch self {
        case .file, .movieHeader: return String(localized: "GPS in the file")
        case .goPro: return String(localized: "GPS from GoPro telemetry")
        case .djiLog(let name): return String(localized: "From DJI flight log \(name)")
        case .sidecar(let name): return String(localized: "From \(name)")
        case .embeddedXMP: return String(localized: "From the file's XMP data")
        case .gpxTrack(let name): return String(localized: "From GPX track \(name)")
        }
    }

    /// What the Inspector says about a time from here; nil for the file's
    /// own capture date (EXIF, QuickTime), which needs no note.
    var timeText: String? {
        switch self {
        case .file: return nil
        case .movieHeader: return String(localized: "From the movie header (UTC)")
        case .goPro: return String(localized: "GPS time from GoPro telemetry")
        default: return placeText
        }
    }
}

/// How exact a place is, as far as its source says.
enum PlaceAccuracy: Hashable, Sendable {
    /// The horizontal error in metres (EXIF's GPSHPositioningError).
    case metres(Double)
    /// GPS dilution of precision (GoPro).
    case dilution(Double)
    /// Placed on a track by time, this far from its nearer point.
    case interpolated(TimeInterval)

    var text: String {
        switch self {
        case .metres(let metres):
            return "±" + Measurement(value: metres, unit: UnitLength.meters)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...1))))
        case .dilution(let value):
            let number = value.formatted(.number.precision(.fractionLength(0...1)))
            return String(localized: "DOP \(number)")
        case .interpolated(let gap):
            let time = Duration.seconds(Int(gap.rounded())).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
            return String(localized: "Interpolated, \(time) from the nearest track point")
        }
    }
}

struct CapturePlace: Equatable, Sendable {
    var location: MediaLocation
    var source: MetadataSource
    var accuracy: PlaceAccuracy?
}

/// When a photo or video was taken.
struct CaptureTime: Equatable, Sendable {
    /// The moment.
    var date: Date
    /// Seconds east of UTC where the source states it.
    var offset: Int?
    /// A camera clock whose zone isn't known (neither stated nor given by a
    /// GPS time beside it): `date` reads it in the Mac's time zone (as the Finder and
    /// Photos do).
    var isCameraClock: Bool
    var source: MetadataSource

    init(_ reading: ClockReading, source: MetadataSource, zone: TimeZone = .current) {
        date = reading.instant(in: zone)
        offset = reading.offset
        isCameraClock = reading.offset == nil
        self.source = source
    }

    /// A moment in UTC (GPS, a movie header).
    init(utc date: Date, source: MetadataSource) {
        self.date = date
        offset = nil
        isCameraClock = false
        self.source = source
    }

    /// As the camera's clock showed it with its offset ("Jun 18, 2024,
    /// 10:31:09 PM (UTC+02:00)"), else in the Mac's time zone.
    var text: String {
        var style = Date.FormatStyle(date: .abbreviated, time: .standard)
        guard let offset else { return date.formatted(style) }
        style.timeZone = TimeZone(secondsFromGMT: offset) ?? .current
        let sign = offset < 0 ? "-" : "+"
        let shown = String(format: "%@%02d:%02d", sign, abs(offset) / 3600, abs(offset) % 3600 / 60)
        return "\(date.formatted(style)) (UTC\(shown))"
    }
}

/// A route: a video's GPS track (GoPro, DJI), spread over its length.
struct GeoTrack: Equatable, Sendable {
    struct Point: Equatable, Sendable {
        var point: GeoPoint
        var altitude: Double?
        var time: Date?
    }

    var points: [Point]
    var source: MetadataSource

    /// At most this many points are kept.
    static let largest = 500

    /// Metres along the points.
    var length: Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.point.distance(to: $1.1.point) }
    }

    /// Evenly thinned to `largest`, the last point kept.
    static func thinned(_ points: [Point]) -> [Point] {
        guard points.count > largest else { return points }
        let step = Double(points.count - 1) / Double(largest - 1)
        return (0..<largest).map { points[Int((Double($0) * step).rounded())] }
    }
}

/// Everything known about when and where a file was taken.
struct CaptureFacts: Equatable, Sendable {
    var time: CaptureTime?
    var place: CapturePlace?
    var track: GeoTrack?
    /// The file couldn't be opened when it was read (a share that stalled
    /// a moment): nothing is known, and nothing is kept as known.
    var unread = false

    var isEmpty: Bool { time == nil && place == nil && track == nil }
}

// MARK: - Files beside a file

/// The files next to a photo or video that say more about it: XMP sidecars
/// (`name.xmp`, the XMP Specification's form, Part 3: "the same name as the
/// main document but with an .xmp extension", first; then `name.ext.xmp`,
/// darktable's and others'; then a video's XDCAM `nameM01.XMP`),
/// a DJI drone's `name.SRT`, a Sony camera's `nameM01.XML`, and the GPX tracks
/// of the folder. Names compare without case. Inside archives: none.
struct Companions: Equatable, Sendable {
    struct File: Equatable, Sendable {
        let url: URL
        let modified: Date?
        var name: String { url.lastPathComponent }
    }

    /// Most specific first.
    var xmp: [File] = []
    var flightLog: File?
    var clipXML: File?
    var tracks: [File] = []

    /// What a cached reading depends on: the files and their dates.
    var stamp: String {
        (xmp + [flightLog, clipXML].compactMap { $0 } + tracks)
            .map { "\($0.url.path)@\($0.modified?.timeIntervalSince1970 ?? -1)" }.joined(separator: "|")
    }

    /// At most this many GPX files of a folder are looked at.
    static let largestTrackCount = 50

    /// Waits on the disk: call it off Swift's threads (`Blocking.run`).
    static func of(_ url: URL, names: FolderNames = .shared) -> Companions {
        guard !ArchivePath.isInside(url) else { return Companions() }
        let folder = url.deletingLastPathComponent()
        let found = names.listing(of: folder)
        let listing = found.names
        guard !listing.isEmpty else { return related(of: url) }
        let name = url.lastPathComponent
        let base = url.deletingPathExtension().lastPathComponent
        func file(_ wanted: String) -> File? {
            guard let actual = listing[wanted.lowercased()], actual != name else { return nil }
            let found = folder.appendingPathComponent(actual)
            return File(url: found, modified: try? found.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        }
        var companions = Companions()
        companions.xmp = [file(base + ".xmp"), file(name + ".xmp")].compactMap { $0 }
        if BrowserModel.mediaKind(of: url) == .video {
            companions.flightLog = file(base + ".srt")
            companions.clipXML = file(base + "M01.xml")
            // XDCAM (XMP Specification Part 3, 1.3.4): "The .XMP file with the same
            // base file name as the XML file contains the XMP for the clip"
            if let clipXMP = file(base + "M01.xmp") { companions.xmp.append(clipXMP) }
        }
        // Their dates from the listing: a folder of thousands of photos
        // doesn't ask the disk for every track again per photo
        companions.tracks = found.tracks.compactMap { track in
            listing[track.name].map { File(url: folder.appendingPathComponent($0), modified: track.modified) }
        }
        return companions
    }

    /// A file the App Sandbox opened alone (its folder can't be listed):
    /// the companions of its own name with another extension, opened to the
    /// app as related items (`RelatedFiles`). A Sony clip's XML and the
    /// folder's GPX tracks have other names: they need the folder.
    static func related(of url: URL) -> Companions {
        guard RelatedFiles.isAlone(url) else { return Companions() }
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        func file(_ name: String) -> File? {
            let candidate = folder.appendingPathComponent(name)
            guard RelatedFiles.open(candidate, beside: url) else { return nil }
            return File(url: candidate, modified: try? candidate.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        }
        var companions = Companions()
        companions.xmp = [file(base + ".xmp"), file(url.lastPathComponent + ".xmp")].compactMap { $0 }
        if BrowserModel.mediaKind(of: url) == .video { companions.flightLog = file(base + ".SRT") ?? file(base + ".srt") }
        return companions
    }
}

/// The names in folders, by their lower-case form; read again when the
/// folder's date changes (checked at most every two seconds, when also the
/// GPX files' dates are read again: a track edited in place leaves the
/// folder's date as it was). Thread-safe; waits on the disk.
final class FolderNames: @unchecked Sendable {
    static let shared = FolderNames()

    /// A folder's names by their lower-case form, and its first
    /// `Companions.largestTrackCount` GPX files (lower case, sorted) with
    /// their dates.
    struct Listing {
        var names: [String: String] = [:]
        var tracks: [(name: String, modified: Date?)] = []
    }

    private struct Known { var checked: Date; var modified: Date?; var listing: Listing }
    private var known: [String: Known] = [:]
    /// Folders being read now: the photos of one folder are read 8 at a
    /// time, and each would list the folder again; the others wait for it.
    private var reading: [String: DispatchGroup] = [:]
    private let lock = NSLock()
    private let recheck: TimeInterval

    init(recheck: TimeInterval = 2) { self.recheck = recheck }

    func listing(of folder: URL) -> Listing {
        let path = BrowserModel.canonicalPath(folder)
        lock.lock()
        if let entry = known[path], Date().timeIntervalSince(entry.checked) < recheck {
            lock.unlock()
            return entry.listing
        }
        if let other = reading[path] {
            lock.unlock()
            other.wait()
            lock.lock()
            defer { lock.unlock() }
            if let entry = known[path] { return entry.listing }
            return Listing()
        }
        let previous = known[path]
        let done = DispatchGroup()
        done.enter()
        reading[path] = done
        lock.unlock()
        defer {
            lock.lock()
            reading[path] = nil
            lock.unlock()
            done.leave()
        }
        let modified = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        var listing = previous?.listing ?? Listing()
        var trackNames = listing.tracks.map(\.name)
        var listed = true
        if previous == nil || previous?.modified != modified || modified == nil {
            listing = Listing()
            trackNames = []
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch { names = []; listed = false }
            for name in names {
                let lower = name.lowercased()
                listing.names[lower] = name
                // Hidden tracks too (hiding is about what the grid shows); "._" files are AppleDouble, no GPX
                if lower.hasSuffix(".gpx"), !lower.hasPrefix("._") { trackNames.append(lower) }
            }
            trackNames.sort()
        }
        listing.tracks = trackNames.prefix(Companions.largestTrackCount).compactMap { lower in
            listing.names[lower].map { name in
                (lower, try? folder.appendingPathComponent(name).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            }
        }
        lock.lock()
        if known.count > 2_000 { known.removeAll(keepingCapacity: true) }
        // A listing that failed (a file opened alone in the sandbox, a share's
        // hiccup) is kept without a date: listed again at the next look
        known[path] = Known(checked: Date(), modified: listed ? modified : nil, listing: listing)
        lock.unlock()
        return listing
    }
}

/// GPX files read, by path and date (a folder's tracks serve all its
/// photos). A file being parsed is parsed once: other callers wait for it.
/// One that gave no track (unreadable a moment on a share, or no track in
/// it) is read again once `retry` has passed. The oldest go when the tracks
/// hold more than `largestPoints` points together or are more than
/// `largestFiles`; the one read last always stays. Parsed for every caller,
/// so within `CaptureReader.budget` but not cancelled with one of them.
/// Blocks: call it off Swift's threads.
final class TrackFiles: @unchecked Sendable {
    static let shared = TrackFiles()

    private final class Entry: @unchecked Sendable {
        let modified: Date?
        var track: GPXTrack?
        /// When it was read without a track (set under the lock).
        var failed: Date?
        /// The track's points (set under the lock).
        var points = 0
        /// Left once `track` is set.
        let parsed = DispatchGroup()
        init(modified: Date?) { self.modified = modified; parsed.enter() }
    }

    private var known: [String: Entry] = [:]
    /// The paths of `known`, the oldest first.
    private var order: [String] = []
    private let lock = NSLock()
    private let read: (URL) -> GPXTrack?
    private let retry: TimeInterval
    private let largestFiles: Int
    private let largestPoints: Int

    /// `largestPoints`: about 320 MB of them, the tracks of a folder of
    /// thousands of hours at a point a second.
    init(retry: TimeInterval = 30, largestFiles: Int = 64, largestPoints: Int = 8_000_000,
         read: @escaping (URL) -> GPXTrack? = { url in
             SidecarFile.read(url, limit: GPXTrack.largest).flatMap { GPXTrack.read($0, over: CaptureReader.limit()) }
         }) {
        self.retry = retry
        self.largestFiles = largestFiles
        self.largestPoints = largestPoints
        self.read = read
    }

    func track(_ file: Companions.File) -> GPXTrack? {
        let path = file.url.path
        lock.lock()
        if let entry = known[path], entry.modified == file.modified,
           entry.failed.map({ Date().timeIntervalSince($0) < retry }) ?? true {
            lock.unlock()
            entry.parsed.wait()
            return entry.track
        }
        let entry = Entry(modified: file.modified)
        known[path] = entry
        order.removeAll { $0 == path }
        order.append(path)
        dropOldest()
        lock.unlock()
        entry.track = read(file.url)
        lock.withLock {
            if let track = entry.track { entry.points = track.pointCount } else { entry.failed = Date() }
            dropOldest()
        }
        entry.parsed.leave()
        return entry.track
    }

    /// Down to the limits (under the lock).
    private func dropOldest() {
        var points = known.values.reduce(0) { $0 + $1.points }
        while order.count > 1, order.count > largestFiles || points > largestPoints {
            points -= known.removeValue(forKey: order.removeFirst())?.points ?? 0
        }
    }
}

// MARK: - Reading

/// Reads a file's capture facts from its header and its companions, in this
/// order of preference:
/// - time: an XMP sidecar (what an editor wrote last), the file's own (EXIF
///   DateTimeOriginal with OffsetTimeOriginal, then DateTimeDigitized with
///   OffsetTimeDigitized; without an offset, the zone the GPS date and time
///   give, `ClockReading.zoned(byUTC:)`; QuickTime's creation date with its
///   offset), Sony's clip XML,
///   XMP inside the file, GoPro's GPS time, a DJI flight log's clock, the
///   movie header (UTC; a GoPro's holds the camera's clock, without zone);
/// - place: an XMP sidecar, the file's own (EXIF GPS, QuickTime ISO 6709,
///   `©xyz`), GoPro's first good fix, a DJI flight log's first fix, Sony's
///   clip XML, XMP inside the file, and for anything still without a place,
///   a GPX track of the folder at the capture time;
/// - track: GoPro's telemetry, else a DJI flight log.
/// Files are only read; nothing is written.
enum CaptureReader {
    /// GoPro payloads read for the first good fix, and for the track.
    static let fixSamples = 120
    static let trackSamples = 300
    /// Two payloads' GPSU agree on the video's start within this. GoPro's
    /// samples: the wrong first gap is off by 1.36 to 1.47 s (`hero8.mp4`,
    /// `max-heromode.mp4`), the later ones by less than 0.07 s.
    static let gpsuAgreement: TimeInterval = 0.25
    /// Telemetry bytes parsed of one file: payloads hold some 10 KB each,
    /// but a crafted table can name one large range as every payload.
    static let largestTelemetry = 64 << 20
    /// CPU seconds the files beside a video, its boxes and its telemetry may
    /// take to read, and a GPX track: several times what the largest whole
    /// files allowed take on a slow core, so only a crafted file is cut.
    static let budget: Double = 30

    /// The check the readers ask on their way, for work on this thread:
    /// true once `cancelled` says so or the thread has spent `budget`
    /// seconds of CPU time from now (waiting for a slow disk isn't counted).
    static func limit(_ budget: Double = budget, cancelled: @escaping () -> Bool = { false }) -> () -> Bool {
        func spent() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
        let end = spent() + budget
        return { cancelled() || spent() > end }
    }

    /// `Blocking.run` with the check that ends the reading (`limit`): the
    /// facts read until then are the answer. A cancelled task's facts are
    /// kept nowhere (`LocationCache`).
    static func reading<T: Sendable>(budget: Double = budget,
                                     _ work: @escaping @Sendable (_ over: @escaping () -> Bool) -> T) async -> T {
        let cancelled = ManagedFlag()
        return await withTaskCancellationHandler {
            await Blocking.run(.utility) { work(limit(budget) { cancelled.isSet }) }
        } onCancel: {
            cancelled.set()
        }
    }

    /// `track`: a GoPro's route read too (hundreds of reads spread over the
    /// video); sorting needs only the time and the place.
    static func facts(of url: URL, companions: Companions? = nil, track wantsTrack: Bool = true) async -> CaptureFacts {
        guard !ArchivePath.isInside(url) else { return CaptureFacts() }
        // The folder and the files beside it: off Swift's threads, they wait on the disk
        let given = companions
        let around = await reading { over -> (Companions, (String, XMPMetadata.Facts)?)? in
            // Only a regular file (`RegularFile`): ImageIO and AVFoundation
            // would wait for ever (uncancellable) for the writer of a FIFO
            // named like a picture or video
            guard RegularFile.canRead(url) else { return nil }
            let companions = given ?? Companions.of(url)
            let sidecar = companions.xmp.lazy.compactMap { file in
                SidecarFile.read(file.url, limit: XMPMetadata.largest).flatMap { XMPMetadata.read($0, over: over) }.map { (file.name, $0) }
            }.first
            return (companions, sidecar)
        }
        guard let (companions, sidecar) = around else { return CaptureFacts(unread: true) }
        var times: [CaptureTime?] = []
        var places: [CapturePlace?] = []
        var track: GeoTrack?
        times.append(sidecar.flatMap { name, facts in facts.time.map { CaptureTime($0, source: .sidecar(name)) } })
        places.append(sidecar.flatMap { name, facts in
            facts.location.map { CapturePlace(location: $0, source: .sidecar(name), accuracy: facts.accuracy.map(PlaceAccuracy.metres)) }
        })
        switch BrowserModel.mediaKind(of: url) {
        case .image:
            let own = await Blocking.run(.utility) { picture(url) }
            times.append(own.time)
            places.append(own.place)
        case .video:
            let own = await video(url, companions: companions, track: wantsTrack)
            times += own.times
            places += own.places
            track = own.track
        default:
            return CaptureFacts()
        }
        var facts = CaptureFacts(time: times.lazy.compactMap { $0 }.first, place: places.lazy.compactMap { $0 }.first, track: track)
        if facts.place == nil, let time = facts.time {
            // (each track read within a budget of its own, `TrackFiles`)
            facts.place = await reading(budget: .infinity) { over in placeOnTracks(at: time.date, companions.tracks, over: over) }
        }
        return facts
    }

    /// The best place on the folder's GPX tracks at `date`.
    static func placeOnTracks(at date: Date, _ files: [Companions.File], tracks: TrackFiles = .shared,
                              over: () -> Bool = { false }) -> CapturePlace? {
        var best: (place: CapturePlace, gap: TimeInterval)?
        for file in files {
            if over() { break }
            guard let track = tracks.track(file), let found = track.place(at: date) else { continue }
            if best == nil || found.gap < best!.gap {
                best = (CapturePlace(location: MediaLocation(point: found.point, altitude: found.altitude),
                                     source: .gpxTrack(file.name), accuracy: .interpolated(found.gap)), found.gap)
            }
        }
        return best?.place
    }

    // MARK: Pictures

    /// ImageIO's properties; for a RAW format only LibRaw reads (where
    /// ImageIO gives none) LibRaw's, as the picture shown has them
    /// (`RawDecoder.properties`). Waits on the disk.
    static func picture(_ url: URL) -> (time: CaptureTime?, place: CapturePlace?) {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = RegularFile.imageSource(url, options: [kCGImageSourceShouldCache: false]),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] {
            return picture(props)
        }
        guard PictureDecoders.format(of: url) == .raw, let data = try? MediaData.readFile(url),
              let facts = RawDecoder.facts(data) else { return (nil, nil) }
        return picture(RawDecoder.properties(facts, orientation: 1))
    }

    static func picture(_ props: [CFString: Any]) -> (time: CaptureTime?, place: CapturePlace?) {
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        var time: CaptureTime?
        for case let (text?, offset) in pictureClocks(exif: exif) {
            if var reading = ClockReading.parse(text) {
                reading.offset = offset.flatMap(ClockReading.offset)
                // MWG: GPSDateStamp and GPSTimeStamp "MAY" give a clock without zone its
                // zone; a measurement interrupted ('V') isn't asked
                if (gps?[kCGImagePropertyGPSStatus] as? String)?.uppercased() != "V",
                   let date = gps?[kCGImagePropertyGPSDateStamp] as? String, let clock = gps?[kCGImagePropertyGPSTimeStamp] as? String,
                   let utc = ClockReading.gpsTime(date: date, time: clock) {
                    reading = reading.zoned(byUTC: utc)
                }
                time = CaptureTime(reading, source: .file)
                break
            }
        }
        var place: CapturePlace?
        if let location = MediaLocation.picture(props) {
            let error = (gps?[kCGImagePropertyGPSHPositioningError] as? NSNumber)?.doubleValue
            place = CapturePlace(location: location, source: .file,
                                 accuracy: error.flatMap { $0.isFinite && $0 >= 0 && $0 < 1_000_000 ? .metres($0) : nil })
        }
        return (time, place)
    }

    /// EXIF's capture times with their offsets, the original first. TIFF's
    /// DateTime is none: the Metadata Working Group's guidelines (2.0, p. 37)
    /// name it the "Modification date of the digital image file".
    static func pictureClocks(exif: [CFString: Any]) -> [(String?, String?)] {
        [(exif[kCGImagePropertyExifDateTimeOriginal] as? String, exif[kCGImagePropertyExifOffsetTimeOriginal] as? String),
         (exif[kCGImagePropertyExifDateTimeDigitized] as? String, exif[kCGImagePropertyExifOffsetTimeDigitized] as? String)]
    }

    // MARK: Videos

    struct VideoFacts {
        var times: [CaptureTime?] = []
        var places: [CapturePlace?] = []
        var track: GeoTrack?
    }

    static func video(_ url: URL, companions: Companions, track wantsTrack: Bool = true) async -> VideoFacts {
        var result = VideoFacts()
        // QuickTime metadata through AVFoundation (also the `mdta` keys iPhones write)
        let asset = AVURLAsset(url: url, options: VideoDetailView.assetOptions(for: url))
        let items = await VideoMetadata.allMetadata(asset)
        var ownTime: CaptureTime?
        for identifier: AVMetadataIdentifier in [.quickTimeMetadataCreationDate, .commonIdentifierCreationDate, .quickTimeUserDataCreationDate] {
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier) where ownTime == nil {
                // A text AVFoundation's date reading makes nonsense of ("20190518",
                // "2019") stays no time; only an item that isn't text is a date
                if let text = try? await item.load(.stringValue) {
                    if let reading = ClockReading.parse(text) { ownTime = CaptureTime(reading, source: .file) }
                } else if let date = try? await item.load(.dateValue) {
                    ownTime = CaptureTime(utc: date, source: .file)
                }
            }
        }
        let ownPlace = await MediaLocation.video(items).map { CapturePlace(location: $0, source: .file) }
        // The boxes, the telemetry and the files beside it: off the main thread, they wait on the disk
        let rest = await reading { over -> (movie: MP4Boxes.Movie?, goPro: (fix: GPMF.Fix?, time: Date?, track: [GeoTrack.Point])?,
                                           dji: DJIFlightLog.Log?, clip: SonyClipXML.Facts?, xmp: XMPMetadata.Facts?) in
            let file = FileBytes(url)
            let movie = file.flatMap { MP4Boxes.read($0, over: over) }
            let goPro = file.flatMap { file in
                movie.flatMap { telemetry(file, $0.telemetry, starts: $0.telemetryStarts, track: wantsTrack, over: over) }
            }
            let dji = companions.flightLog.flatMap { SidecarFile.read($0.url, limit: DJIFlightLog.largest) }
                .flatMap { DJIFlightLog.read($0, over: over) }
            let clip = companions.clipXML.flatMap { SidecarFile.read($0.url, limit: SonyClipXML.largest) }.flatMap(SonyClipXML.read)
            let xmp = movie?.xmp.flatMap { XMPMetadata.read(Data($0), over: over) }
            return (movie, goPro, dji, clip, xmp)
        }
        // A date AVFoundation reports that is the movie header's own moment
        // (without zone, or as UTC) ranks as the header (a GoPro writes its
        // local clock there)
        if let time = ownTime, (time.offset ?? 0) == 0, let created = rest.movie?.created, abs(time.date.timeIntervalSince(created)) < 1 {
            ownTime = nil
        }
        let djiName = companions.flightLog?.name ?? ""
        let clipName = companions.clipXML?.name ?? ""
        result.times = [
            ownTime,
            rest.clip?.time.map { CaptureTime($0, source: .sidecar(clipName)) },
            rest.xmp?.time.map { CaptureTime($0, source: .embeddedXMP) },
            rest.goPro?.time.map { CaptureTime(utc: $0, source: .goPro) },
            rest.dji?.start.map { CaptureTime($0, source: .djiLog(djiName)) },
            rest.movie.flatMap { movie in
                movie.created.map { created in
                    // A GoPro (a telemetry track tells it) writes its own
                    // clock there, without zone, like EXIF; other cameras UTC
                    movie.telemetry.isEmpty ? CaptureTime(utc: created, source: .movieHeader)
                        : CaptureTime(ClockReading(floating: created, offset: nil), source: .file)
                }
            },
        ]
        result.places = [
            ownPlace,
            rest.movie?.location.map { CapturePlace(location: $0, source: .file) },
            rest.goPro?.fix.map { fix in
                CapturePlace(location: MediaLocation(point: fix.point, altitude: fix.altitude,
                                                     altitudeReference: fix.isAboveSeaLevel ? .seaLevel : .ellipsoid), source: .goPro,
                             accuracy: fix.dilution.map(PlaceAccuracy.dilution))
            },
            rest.dji?.first.flatMap { record in
                record.point.map {
                    CapturePlace(location: MediaLocation(point: $0, altitude: record.altitude, heightOverTakeOff: record.height),
                                 source: .djiLog(djiName))
                }
            },
            rest.clip?.location.map { CapturePlace(location: $0, source: .sidecar(clipName)) },
            rest.xmp?.location.map { CapturePlace(location: $0, source: .embeddedXMP, accuracy: rest.xmp?.accuracy.map(PlaceAccuracy.metres)) },
        ]
        if let points = rest.goPro?.track, points.count > 1 {
            result.track = GeoTrack(points: points, source: .goPro)
        } else if let log = rest.dji, log.track.count > 1 {
            // The drone's clock has no zone: its track's times are read in the Mac's
            let points = log.track.compactMap { record in
                record.point.map { GeoTrack.Point(point: $0, altitude: record.altitude, time: record.clock?.instant()) }
            }
            result.track = GeoTrack(points: GeoTrack.thinned(points), source: .djiLog(djiName))
        }
        return result
    }

    /// GoPro's first good fix (else its first locked one), the video's start by GPS time (a
    /// locked fix's time less its place in the video: its payload's start, and its share of the
    /// payload's length by its place among the payload's samples; GPS9's first such fix, GPS5's
    /// first payload whose start the next timed payload confirms within `gpsuAgreement`, else
    /// the last one read), and a track of one
    /// fix per payload read, at most `trackSamples` payloads spread over the
    /// video (none without `track`). Nil when the telemetry has no GPS.
    /// Ends early at `over` or `largestTelemetry` bytes, with what was found.
    static func telemetry(_ file: ByteSource, _ samples: [Range<UInt64>], starts: [Double] = [],
                          track wantsTrack: Bool = true,
                          over: () -> Bool = { false }) -> (fix: GPMF.Fix?, time: Date?, track: [GeoTrack.Point])? {
        guard !samples.isEmpty else { return nil }
        var bytesLeft = largestTelemetry
        func fixes(_ index: Int) -> [GPMF.Fix] {
            let range = samples[index]
            guard range.count <= min(MP4Boxes.largestSample, bytesLeft),
                  let bytes = file.read(at: range.lowerBound, count: Int(range.count)) else { return [] }
            bytesLeft -= bytes.count
            return GPMF.fixes(in: bytes)
        }
        // The first good fix; failing that (a dilution never under 5), the first locked one
        var first: GPMF.Fix?
        var locked: GPMF.Fix?
        var time: Date?
        // The start a payload's GPSU gives, waiting for the next timed payload to agree
        var candidate: Date?
        for index in 0..<min(samples.count, fixSamples) {
            if over() { break }
            let found = fixes(index).filter(\.isLocked)
            if locked == nil { locked = found.first }
            if first == nil { first = found.first(where: \.isGood) }
            // The video began this long before the sample: its payload's
            // start, and the sample's share of the payload (GPS9 times each
            // sample, and a locked one may come after unlocked ones)
            // A sample's own time (GPS9) before its payload's GPSU (HERO11: GPSU
            // 1.4 to 1.5 s after the GPS9 time of the GPS5 sample it is given with)
            if time == nil, let timed = found.first(where: { $0.time != nil && !$0.hasStreamTime })
                ?? found.first(where: { $0.time != nil }), let fixTime = timed.time {
                // Without the payloads' times: one second each, as `payloadLength` takes it
                let start = index < starts.count ? starts[index] : Double(index)
                let within = Double(timed.sample) / Double(max(1, timed.samples)) * payloadLength(index, starts: starts)
                let estimate = fixTime.addingTimeInterval(-(start + within))
                if !timed.hasStreamTime {
                    time = estimate
                } else if let candidate, abs(estimate.timeIntervalSince(candidate)) <= gpsuAgreement {
                    // GoPro (gpmf-parser issue #160): GPSU is timed wrong in the first
                    // payloads of HERO10 and earlier, "observable as the GPSU gap between
                    // the early payloads is wrong"; "use a later payload and compute back".
                    // The first payload whose start the next timed one confirms
                    time = candidate
                } else {
                    candidate = estimate
                }
            }
            if first != nil, time != nil { break }
        }
        // None confirmed: the latest payload read, as GoPro advises
        time = time ?? candidate
        first = first ?? locked
        var track: [GeoTrack.Point] = []
        // Rounded up: at most `trackSamples` payloads read
        let step = max(1, (samples.count + trackSamples - 1) / trackSamples)
        for index in stride(from: 0, to: wantsTrack ? samples.count : 0, by: step) {
            if over() { break }
            if let fix = fixes(index).first(where: \.isLocked) {
                track.append(GeoTrack.Point(point: fix.point, altitude: fix.altitude, time: fix.time))
            }
        }
        if first == nil, time == nil, track.isEmpty { return nil }
        return (first, time, GeoTrack.thinned(track))
    }

    /// How long a telemetry payload lasts in the video: up to the next
    /// payload's start (the last one: from the one before it), else the
    /// second GoPro writes each payload for.
    static func payloadLength(_ index: Int, starts: [Double]) -> Double {
        func gap(_ a: Int, _ b: Int) -> Double? {
            guard a >= 0, b < starts.count, a < b else { return nil }
            let length = starts[b] - starts[a]
            return length.isFinite && length > 0 && length < 3_600 ? length : nil
        }
        return gap(index, index + 1) ?? gap(index - 1, index) ?? 1
    }
}

extension ClockReading {
    /// EXIF's OffsetTime* ("+02:00", "-05:30"); nil for anything else.
    static func offset(_ text: String) -> Int? {
        let value = text.trimmingCharacters(in: .whitespaces)
        guard value.range(of: #"^[+-]\d\d:\d\d$"#, options: .regularExpression) != nil,
              let hours = Int(value.dropFirst().prefix(2)), let minutes = Int(value.suffix(2)), minutes < 60,
              hours * 60 + minutes <= 18 * 60 else { return nil }
        return (value.hasPrefix("-") ? -1 : 1) * (hours * 3600 + minutes * 60)
    }
}

// MARK: - Cache

/// The capture facts read so far, by file: its path, its modification date
/// and its companions' (an XMP sidecar or a GPX track edited reads it again),
/// so sorting again (another origin, the same folder later, search results)
/// reads no header twice. A GoPro's route is read only when asked for
/// (the Inspector, the Atlas), not for sorting. Thread-safe.
final class LocationCache: @unchecked Sendable {
    static let shared = LocationCache()

    private struct Known { let stamp: String; let facts: CaptureFacts; let withTrack: Bool }
    private var known: [String: Known] = [:]
    private let lock = NSLock()
    /// The file, its companions, whether its route is wanted.
    private let read: @Sendable (URL, Companions, Bool) async -> CaptureFacts
    private let companions: @Sendable (URL) -> Companions
    /// More files than this and the oldest knowledge goes (all of it: the
    /// entries are small, a folder read again is quick).
    private let limit: Int

    init(limit: Int = 500_000,
         companions: @escaping @Sendable (URL) -> Companions = { Companions.of($0) },
         read: @escaping @Sendable (URL, Companions, Bool) async -> CaptureFacts = {
             await CaptureReader.facts(of: $0, companions: $1, track: $2)
         }) {
        self.limit = limit
        self.companions = companions
        self.read = read
    }

    private func stamp(_ modified: Date?, _ companions: Companions) -> String {
        "\(modified?.timeIntervalSince1970 ?? -1)|\(companions.stamp)"
    }

    private func cachedFacts(_ url: URL, stamp: String, track: Bool) -> CaptureFacts? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = known[BrowserModel.canonicalPath(url)], entry.stamp == stamp, entry.withTrack || !track else { return nil }
        return entry.facts
    }

    /// One file's facts, from the cache or the file and its companions;
    /// `track`: with a GoPro's route (read then if the facts known lack it).
    /// The companions are looked up off Swift's threads (they wait on the
    /// disk; eight at a time on a stalled share would hold the pool).
    func facts(of url: URL, modified: Date?, track: Bool = true) async -> CaptureFacts {
        let companions = companions
        let around = await Blocking.run(.utility) { companions(url) }
        let stamp = stamp(modified, around)
        if let cached = cachedFacts(url, stamp: stamp, track: track) { return cached }
        let facts = await read(url, around, track)
        if !Task.isCancelled, !facts.unread { store(facts, for: url, stamp: stamp, withTrack: track) }
        return facts
    }

    private func store(_ facts: CaptureFacts, for url: URL, stamp: String, withTrack: Bool) {
        lock.lock(); defer { lock.unlock() }
        if known.count >= limit { known.removeAll(keepingCapacity: true) }
        known[BrowserModel.canonicalPath(url)] = Known(stamp: stamp, facts: facts, withTrack: withTrack)
    }

    func point(of url: URL, modified: Date?) async -> GeoPoint? {
        await facts(of: url, modified: modified, track: false).place?.location.point
    }

    /// The places of many files, eight read at a time; stops early when
    /// cancelled (what wasn't read is left out of the answer).
    func points(of files: [(url: URL, modified: Date?)]) async -> [URL: GeoPoint?] {
        await withTaskGroup(of: (URL, GeoPoint?).self) { group in
            var result: [URL: GeoPoint?] = [:]
            var pending = files[...]
            func addNext() {
                guard !Task.isCancelled, let file = pending.popFirst() else { return }
                group.addTask { (file.url, await self.point(of: file.url, modified: file.modified)) }
            }
            for _ in 0..<8 { addNext() }
            for await (url, point) in group {
                if !Task.isCancelled { result[url] = .some(point) }
                addNext()
            }
            return result
        }
    }
}

