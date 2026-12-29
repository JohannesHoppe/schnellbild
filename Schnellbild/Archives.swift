import Foundation
import AppKit
import ImageIO
import Security
import CArchives
import VLCFrames

// MARK: - Names and paths

enum ArchiveFormat: Equatable {
    /// `tar` also gzipped (".tar.gz", ".tgz"): the reader finds that out.
    case zip, rar, sevenZip, tar
}

/// Which files are archives the grid opens like folders. A split archive is
/// shown once, by its first volume; a download still in progress
/// ("x.rar.part", "x.zip.crdownload") counts by the name it will have.
enum ArchiveName {
    /// The format of a file shown as an archive: by its name, else by what
    /// its first bytes showed when they were read (`ContentSniffer`: "x.bin"
    /// that is a ZIP). No disk access.
    static func format(ofFile url: URL) -> ArchiveFormat? {
        format(of: url.lastPathComponent) ?? ContentSniffer.shared.known(url)?.archiveFormat
    }

    /// The extensions of archives, each with its format (comic books are
    /// ZIP, RAR, 7z and tar archives under their own names). Besides them
    /// ".001", a split by bytes, and ".gz", by the extension before them:
    /// `format(of:)`.
    /// `FormatListTests` holds them to site/formats.json.
    static let formats: [String: ArchiveFormat] = [
        "zip": .zip, "cbz": .zip, "7z": .sevenZip, "cb7": .sevenZip, "rar": .rar, "cbr": .rar,
        "tar": .tar, "tgz": .tar, "cbt": .tar,
    ]

    /// The format of a file shown as an archive, nil for anything else
    /// (also for the later volumes of a split archive).
    static func format(of name: String) -> ArchiveFormat? {
        guard !name.hasPrefix("._") else { return nil }
        let base = DownloadName.finalName(of: name).lowercased() as NSString
        if base.pathExtension == "001" {
            // a split by bytes: "x.7z.001", "x.zip.001"
            switch (base.deletingPathExtension as NSString).pathExtension {
            case "7z":  return .sevenZip
            case "zip": return .zip
            default:    return nil
            }
        }
        if base.pathExtension == "gz" {
            // "x.tar.gz"; any other gzipped file is no archive of files
            return (base.deletingPathExtension as NSString).pathExtension == "tar" ? .tar : nil
        }
        guard let format = formats[base.pathExtension] else { return nil }
        // "x.part2.rar" and later are read through "x.part1.rar"
        if format == .rar, let part = rarPart(of: base as String), part != 1 { return nil }
        return format
    }

    /// What a name ends in as an archive or any other file: its extension,
    /// "tar.gz" with both parts ("" without one).
    static func ending(of name: String) -> String {
        let name = name as NSString
        let ext = name.pathExtension
        let before = (name.deletingPathExtension as NSString).pathExtension
        return ext.lowercased() == "gz" && before.lowercased() == "tar" ? "\(before).\(ext)" : ext
    }

    /// The N of "x.partN.rar".
    static func rarPart(of name: String) -> Int? {
        let stem = (name.lowercased() as NSString).deletingPathExtension as NSString
        guard stem.pathExtension.hasPrefix("part") else { return nil }
        return Int(stem.pathExtension.dropFirst(4))
    }

    /// For a later volume, the names its first volume can have; empty for
    /// anything else. New-style RAR as UnRAR's `VolNameToFirstName`: the
    /// later volume's width, the rightmost digit 1 and the others 0
    /// ("x.part0002.rar" → "x.part0001.rar"), then each narrower width, since
    /// `NextVolumeName` widens a number only past all nines ("x.part10.rar"
    /// after "x.part9.rar"). "x.z01" … "x.z99" are a split ZIP's segments
    /// (APPNOTE 8.3.3) or old-style RAR volumes (`NextVolumeName` goes on
    /// from "x.y99" to "x.z00"): either first volume.
    static func firstVolumeNames(of name: String) -> [String] {
        let lower = name.lowercased() as NSString
        let ext = lower.pathExtension
        let stem = (name as NSString).deletingPathExtension
        if ext == "rar", let part = rarPart(of: name), part > 1 {
            let base = (stem as NSString).deletingPathExtension
            let width = (stem as NSString).pathExtension.count - "part".count
            return (1...max(width, 1)).reversed().map { "\(base).part\(String(repeating: "0", count: $0 - 1))1.rar" }
        }
        if ext.hasPrefix("z"), let part = oldStyleRarPart(ext) {
            return part % 100 == 0 ? ["\(stem).rar"] : ["\(stem).zip", "\(stem).rar"]
        }
        if oldStyleRarPart(ext) != nil { return ["\(stem).rar"] }
        // 7-Zip's volumes: the number padded with zeros to three digits,
        // wider past ".999" (`MultiOutStream.cpp`), so never "0" before four
        if ext.count >= 3, ext.allSatisfy({ ("0"..."9").contains($0) }), ext.count == 3 || !ext.hasPrefix("0"),
           let n = Int(ext), n > 1 { return ["\(stem).001"] }
        return []
    }

    /// The letters of old-style RAR volumes as UnRAR's `NextVolumeName`
    /// counts them: "x.r00" to "x.r99", then the letter goes up by one
    /// ("x.s00" … "x.z99", "x.{00" …), the number always two digits. "~"
    /// (volumes 1200 to 1299) is the last printable ASCII character it reaches.
    static let oldStyleLetters = Array("rstuvwxyz{|}~")

    /// An old-style RAR volume's number by its extension ("r00" 0, "r99"
    /// 99, "s00" 100, "z05" 805), lower case; nil for any other extension.
    static func oldStyleRarPart(_ ext: String) -> Int? {
        guard ext.count == 3, let letter = oldStyleLetters.firstIndex(of: ext.first!),
              ext.dropFirst().allSatisfy({ ("0"..."9").contains($0) }), let number = Int(ext.dropFirst()) else { return nil }
        return letter * 100 + number
    }

    /// The extension of old-style RAR volume `part` (0 "r00", 100 "s00").
    static func oldStyleRarExtension(_ part: Int) -> String? {
        guard part >= 0, part < oldStyleLetters.count * 100 else { return nil }
        return String(format: "%@%02d", String(oldStyleLetters[part / 100]), part % 100)
    }

    /// The files libarchive reads one after the other: "x.7z.001", ".002" …;
    /// "x.z01", "x.z02" … and "x.zip" last; else the file itself. Reads the
    /// folder, so off the main thread; of an archive inside another one,
    /// `among` holds the files beside it.
    static func volumes(of url: URL, among files: [URL]? = nil) -> [URL] {
        let name = url.lastPathComponent
        // The folder is listed only for names that can have further parts
        if name.lowercased().hasSuffix(".001") {
            let folder = Siblings(of: url, among: files)
            let stem = String(name.dropLast(4))
            var parts: [URL] = []
            for i in 1... {
                guard let part = folder[stem + String(format: ".%03d", i)] else { break }
                parts.append(part)
            }
            return parts.isEmpty ? [url] : parts
        }
        if (name as NSString).pathExtension.lowercased() == "zip" {
            let folder = Siblings(of: url, among: files)
            let stem = (name as NSString).deletingPathExtension
            var parts: [URL] = []
            for i in 1... {
                guard let part = folder[stem + String(format: ".z%02d", i)] else { break }
                parts.append(part)
            }
            return parts + [url]
        }
        return [url]
    }

    /// Every file of the archive on disk (for the Trash and for moving): its
    /// volumes, for a RAR also "x.partN.rar" or "x.r00" ….
    static func allFiles(of url: URL, among files: [URL]? = nil) -> [URL] {
        guard format(of: url.lastPathComponent) == .rar else { return volumes(of: url, among: files) }
        let folder = Siblings(of: url, among: files)
        // The parts are named after the archive's final name (the first part
        // can still be downloading: "x.part1.rar.part")
        let name = DownloadName.finalName(of: url.lastPathComponent)
        let lower = name.lowercased()
        var files = [url]
        if rarPart(of: lower) != nil {
            // UnRAR's `NextVolumeName`: the first volume's width, wider only
            // past all nines ("x.part9.rar" → "x.part10.rar", "x.part0001.rar"
            // → "x.part0002.rar")
            let numbered = (name as NSString).deletingPathExtension as NSString
            let stem = numbered.deletingPathExtension
            let width = numbered.pathExtension.count - "part".count
            for i in 2... {
                guard let found = folder[stem + ".part" + String(format: "%0\(width)d", i) + ".rar"] else { break }
                files.append(found)
            }
        } else {
            let stem = (name as NSString).deletingPathExtension
            for i in 0... {
                guard let ext = oldStyleRarExtension(i), let part = folder["\(stem).\(ext)"] else { break }
                files.append(part)
            }
        }
        return files
    }

    /// The files next to an archive, looked up by name ignoring case (the
    /// volumes of "MOVIE.PART1.RAR" are "MOVIE.PART2.RAR" …, also on
    /// case-sensitive volumes). The folder is listed once.
    /// A folder the App Sandbox doesn't let the app list (an archive dropped
    /// alone): each volume looked up by its name and opened to the app as a
    /// related item, when it is one (`RelatedFiles`: "x.r00", "x.z01",
    /// "x.7z.002"; "x.part2.rar" isn't).
    private struct Siblings {
        private let byName: [String: URL]
        private let alone: URL?
        init(of url: URL, among files: [URL]?) {
            if let files {
                byName = Dictionary(files.map { ($0.lastPathComponent.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
                alone = nil
                return
            }
            let folder = url.deletingLastPathComponent()
            let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
            byName = Dictionary((names ?? []).map { ($0.lowercased(), folder.appendingPathComponent($0)) }, uniquingKeysWith: { a, _ in a })
            alone = names == nil && RelatedFiles.isAlone(url) ? url : nil
        }
        subscript(name: String) -> URL? {
            if let found = byName[name.lowercased()] { return found }
            guard let alone else { return nil }
            let candidate = alone.deletingLastPathComponent().appendingPathComponent(name)
            return RelatedFiles.open(candidate, beside: alone) ? candidate : nil
        }
    }

    /// Opens the further volumes of an archive the App Sandbox opened alone
    /// to the app (UnRAR finds them by their names itself).
    static func openVolumes(of url: URL) {
        guard RelatedFiles.isAlone(url) else { return }
        _ = allFiles(of: url)
    }
}

extension GridEntry {
    /// An archive on disk, shown as a folder (not a real folder named like
    /// one). By its path only; of one inside another archive only that
    /// archive's list tells it from a folder (`GridEntry.init`).
    static func isArchive(_ url: URL, kind: Kind) -> Bool {
        kind == .folder && ArchivePath.split(url).map { $0.inner.isEmpty } ?? false
    }
}

/// A place inside an archive is a file URL running through the archive
/// file: ".../Holiday.zip/Day 1/a.jpg". The model, the history and the grid
/// treat it like any folder or file; reading goes through `ArchiveStore`.
enum ArchivePath {
    /// The archive and the path inside it ("" for its top), for a URL
    /// through an archive; nil otherwise. By the name only (no file system
    /// access), except that folders named like an archive which a listing
    /// has met (`noteFolder`) are folders, and that files whose content
    /// showed an archive (`ContentSniffer`) are archives.
    static func split(_ url: URL) -> (archive: URL, inner: String)? {
        let components = url.standardizedFileURL.pathComponents
        guard components.count > 1 else { return nil }
        // A file whose content showed an archive, unless a listing has met
        // a folder there since (the file unpacked under its name)
        let sniffed = ContentSniffer.shared.archive(containing: url).flatMap { isNotedFolder($0.archive) ? nil : $0 }
        for i in 1..<components.count where ArchiveName.format(of: components[i]) != nil {
            let path = NSString.path(withComponents: Array(components[...i]))
            if isNotedFolder(path) { continue }
            // A file further up whose content showed an archive holds this
            // name inside it ("backup/Trip.zip/" is a folder of "backup")
            if let sniffed, BrowserModel.canonicalPath(URL(fileURLWithPath: path)).hasPrefix(sniffed.archive + "/") {
                return (URL(fileURLWithPath: sniffed.archive, isDirectory: false), sniffed.inner)
            }
            let archive = URL(fileURLWithPath: path, isDirectory: false)
            return (archive, components[(i + 1)...].joined(separator: "/"))
        }
        if let sniffed {
            return (URL(fileURLWithPath: sniffed.archive, isDirectory: false), sniffed.inner)
        }
        return nil
    }

    private static let slash = UInt8(ascii: "/")

    /// The parts of a path, empty ones left out. Split at the bytes: as
    /// `Character`s a "/" and a combining mark or joiner after it are one,
    /// and no separator, while the file system and URLs part names there.
    static func parts(_ path: String) -> [Substring] {
        path.utf8.split(separator: slash).map { Substring($0) }
    }

    /// The folder a path inside an archive lies in, "" for its top (parted
    /// as `parts` does).
    static func parent(_ path: String) -> String {
        path.utf8.lastIndex(of: slash).map { String(path[..<$0]) } ?? ""
    }

    /// What of a path inside an archive lies below `folder` ("": all of
    /// it), nil when it lies elsewhere (parted as `parts` does).
    static func remainder(of path: String, below folder: String) -> String? {
        guard !folder.isEmpty else { return path }
        var left = folder.utf8.reduce(1) { $1 == slash ? $0 + 1 : $0 }
        guard let end = path.utf8.firstIndex(where: { byte in
            if byte == slash { left -= 1 }
            return left == 0
        }), path[..<end] == folder else { return nil }
        return String(path[path.utf8.index(after: end)...])
    }

    private static let foldersLock = NSLock()
    nonisolated(unsafe) private static var folders: Set<String> = []

    /// A real folder with an archive's name ("Trip.zip/"), met when listing.
    /// Kept by canonical path, as `split` looks it up (an item that
    /// doesn't exist keeps "/private" in its standardized path).
    static func noteFolder(_ url: URL) {
        let path = BrowserModel.canonicalPath(url)
        foldersLock.lock(); folders.insert(path); foldersLock.unlock()
    }

    /// An archive file met when listing, where a folder of that name was
    /// before (trashed and replaced).
    static func noteArchive(_ url: URL) {
        let path = BrowserModel.canonicalPath(url)
        foldersLock.lock(); folders.remove(path); foldersLock.unlock()
    }

    private static func isNotedFolder(_ path: String) -> Bool {
        let path = BrowserModel.canonicalPath(URL(fileURLWithPath: path))
        foldersLock.lock(); defer { foldersLock.unlock() }
        return folders.contains(path)
    }

    /// A file or folder inside an archive (not the archive itself).
    static func isInside(_ url: URL) -> Bool {
        guard let (_, inner) = split(url) else { return false }
        return !inner.isEmpty
    }

    /// Whether `url` is an archive or a place inside one (not a folder
    /// named like one), the file system asked off the main thread only for
    /// a name that looks like one: where the listings and walks read from
    /// `ArchiveStore` instead of the disk.
    static func readsFromArchive(_ url: URL) async -> Bool {
        guard split(url) != nil else { return false }
        return await Blocking.run(.userInitiated) { splitChecked(url) != nil }
    }

    /// Splits only where the archive is a real file, not a folder named
    /// like one. Touches the file system.
    /// Each folder met is noted and the path split again for an archive
    /// further in; a split that names a folder it already met ends it.
    static func splitChecked(_ url: URL) -> (archive: URL, inner: String)? {
        var met: Set<String> = []
        while let found = split(url) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: found.archive.path, isDirectory: &isDirectory) else { return nil }
            guard isDirectory.boolValue else { return found }
            noteFolder(found.archive)
            guard met.insert(BrowserModel.canonicalPath(found.archive)).inserted else { return nil }
        }
        return nil
    }
}

// MARK: - Errors

enum ArchiveError: LocalizedError, Equatable {
    /// Protected, and none of the remembered passwords opens it.
    case needsPassword
    /// Encrypted 7z (libarchive can't decrypt it).
    case encryptionUnsupported
    /// Ends before this entry: still downloading, or a volume is missing.
    case incomplete
    case notFound
    case unreadable(String)
    /// Larger than a picture read into memory may be (`ArchiveStore.largestRead`).
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .needsPassword:          return String(localized: "Wrong password for this archive.")
        case .encryptionUnsupported:  return String(localized: "Schnellbild can't open encrypted 7z archives.")
        case .incomplete:             return String(localized: "The archive is incomplete: still downloading, a part missing, or damaged.")
        case .notFound:               return String(localized: "A file listed in this archive is missing.")
        case .unreadable(let reason): return String(localized: "The archive can't be read: \(reason)")
        case .tooLarge:               return String(localized: "This file is too large to show from inside an archive.")
        }
    }
}

// MARK: - Entries and readers

/// One entry of an archive. `path` is "/"-separated, without a leading or
/// trailing "/".
struct ArchiveItem: Equatable {
    let path: String
    let isDirectory: Bool
    /// Unpacked; -1 where the archive doesn't say.
    var size: Int64
    var knownSize: Int? { size >= 0 ? Int(size) : nil }
    let modified: Date?
    let encrypted: Bool
    /// A hard link (RAR, tar) or RAR's file copy: the entry whose data it has
    /// (it has none of its own).
    var source: String? = nil
    /// Encrypted, and a wrong password fails before any data comes out
    /// (RAR5's password check value): the first bytes prove the password.
    var passwordChecked = false
}

/// What a walk does with an entry.
enum ArchiveVisit {
    case skip
    case stop
    /// The data in chunks; the sink returns false to end the walk there
    /// (the reader goes no further, not even past the rest of the entry).
    /// `done` follows, with the reason when it didn't end well (nil when the
    /// sink stopped it).
    case read(sink: (UnsafeRawBufferPointer) -> Bool, done: (ArchiveError?) -> Void)
}

/// Reads an archive front to back (the formats are streams; ZIP's central
/// directory makes skipping cheap). Runs on a background thread.
protocol ArchiveReader {
    /// Returns whether the archive was read to its end (false: a partial
    /// download, or a later volume is missing; true also when the visitor
    /// ended the walk). `listOnly` reads the names without unpacking (no
    /// `.read` then).
    func walk(password: String?, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool
}

extension ArchiveReader {
    /// Reads the first file entry at `path` through `sink` and ends the walk
    /// there. Returns nil when it was read whole (or the sink ended it),
    /// else why not: `.notFound` when the walk never got to it (also when
    /// `stop` ended the walk first). `solid`: skipping an entry unpacks it
    /// (solid RAR, 7z), so the entries before are passed through a sink
    /// that drops their bytes and asks `stop` as they come: a stream left
    /// stops on the way, not after a large entry before it.
    func readEntry(_ path: String, password: String?, solid: Bool = false, stop: @escaping () -> Bool = { false },
                   sink: @escaping (UnsafeRawBufferPointer) -> Bool) throws -> ArchiveError? {
        var outcome: ArchiveError? = .notFound
        var done = false
        _ = try walk(password: password, listOnly: false) { item in
            if done || stop() { return .stop }
            guard item.path == path, !item.isDirectory else {
                return solid && !item.isDirectory ? .read(sink: { _ in !stop() }, done: { _ in }) : .skip
            }
            return .read(sink: sink, done: { outcome = $0; done = true })
        }
        return outcome
    }
}

/// RAR (all versions, solid, volumes, passwords) through UnRAR.
struct RarReader: ArchiveReader {
    let url: URL
    /// The archive's volumes, when it lies inside another archive.
    var parts: [ArchivePart] = []
    /// What the archive's header says, as the last walk opened it.
    let flags = Flags()

    /// Solid (reaching a file means unpacking every file before it), and
    /// part of a set of volumes.
    final class Flags: @unchecked Sendable {   // state behind `lock`
        private let lock = NSLock()
        private var value = (solid: false, volume: false)
        var current: (solid: Bool, volume: Bool) {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    func walk(password: String?, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool {
        var result: Int32 = 0
        var asked: Int32 = 0
        let files = parts.isEmpty ? nil : PartFiles(parts)
        defer { withExtendedLifetime(files) {} }
        // (a path no file can have: UnRAR asks `files` for the names it opens)
        let path = files == nil ? url.path : "/dev/null/\(url.lastPathComponent)"
        let opened: OpaquePointer?
        if let files {
            var source = files.source
            opened = sb_rar_open(path, password, listOnly ? 1 : 0, &source, &result, &asked)
        } else {
            opened = sb_rar_open(path, password, listOnly ? 1 : 0, nil, &result, &asked)
        }
        guard let rar = opened else {
            throw files?.failure ?? Self.error(result, passwordAsked: asked != 0)
        }
        defer { sb_rar_close(rar) }
        flags.current = (sb_rar_solid(rar) != 0, sb_rar_volume(rar) != 0)
        var entry = SBRarEntry()
        var seen = 0
        while true {
            let r = sb_rar_next(rar, &entry)
            // ERAR_END_ARCHIVE; a download still in progress ends where it
            // has got to, as does a file cut short under its final name
            if r == 10 {
                return sb_rar_volume_missing(rar) == 0 && sb_rar_cut_short(rar) == 0 && !DownloadName.isPartial(url.lastPathComponent)
            }
            if r != 0 {
                // Encrypted names: a wrong password shows as damaged data
                if seen == 0, sb_rar_headers_encrypted(rar) != 0 { throw ArchiveError.needsPassword }
                if let failure = files?.failure, failure != .incomplete { throw failure }
                if seen > 0 || sb_rar_volume_missing(rar) != 0 { return false }   // ends early
                throw Self.error(r, passwordAsked: sb_rar_password_asked(rar) != 0)
            }
            seen += 1
            if entry.split_before != 0 { _ = sb_rar_skip(rar); continue }   // the rest of a file from the last volume
            // A hard link or file copy: a file with another entry's data,
            // listed with it (a read gets its data through that entry)
            var source: String?
            if entry.redirect_type == 4 || entry.redirect_type == 5 {
                var buffer = [CChar](repeating: 0, count: 4096 * 4)
                sb_rar_redirect_utf8(&entry, &buffer, buffer.count)
                let cleaned = Self.clean(String(cString: buffer).replacingOccurrences(of: "\\", with: "/"))
                if !cleaned.isEmpty { source = cleaned }
            }
            // A link or junction (nothing to show, no data to check a
            // password on); a copy has no data of its own to read
            if entry.redirect_type != 0 && (source == nil || !listOnly) { _ = sb_rar_skip(rar); continue }
            let name = String(cString: sb_rar_name(rar))
            // UnRAR's placeholder for a size not stored (a file packed from a stream)
            let size = entry.size == 0x7fff_ffff_7fff_ffff ? -1 : Int64(clamping: entry.size)
            let item = ArchiveItem(path: Self.clean(name), isDirectory: entry.is_directory != 0, size: size,
                                   modified: entry.modified > 0 ? Date(timeIntervalSince1970: TimeInterval(entry.modified)) : nil,
                                   encrypted: entry.is_encrypted != 0, source: source, passwordChecked: entry.password_checked != 0)
            switch visit(item) {
            case .stop:
                return true
            case .skip:
                if sb_rar_skip(rar) != 0 { return false }
            case .read(let sink, let done):
                let box = SinkBox(sink)
                let r = sb_rar_read(rar, { context, bytes, count in
                    let box = Unmanaged<SinkBox>.fromOpaque(context!).takeUnretainedValue()
                    return box.sink(UnsafeRawBufferPointer(start: bytes, count: count)) ? 1 : 0
                }, Unmanaged.passUnretained(box).toOpaque())
                withExtendedLifetime(box) {}
                if r == 0 { done(nil); if box.stopped { return true }; continue }
                if sb_rar_volume_missing(rar) != 0 { done(.incomplete); return false }
                // The archive around it failed, or doesn't hold all of it
                if let failure = files?.failure { done(failure); return false }
                // A wrong password: RAR5 says so, RAR4 fails its checksum
                if r == 22 || r == 24 || (item.encrypted && r == 12) { done(.needsPassword) }
                else { done(Self.error(r, passwordAsked: false)) }
            }
        }
    }

    private final class SinkBox {
        private let wrapped: (UnsafeRawBufferPointer) -> Bool
        /// The sink ended the walk.
        var stopped = false
        init(_ sink: @escaping (UnsafeRawBufferPointer) -> Bool) { wrapped = sink }
        func sink(_ bytes: UnsafeRawBufferPointer) -> Bool {
            if wrapped(bytes) { return true }
            stopped = true
            return false
        }
    }

    /// A path inside the archive: no empty, "." or ".." parts (an entry
    /// named "../x.jpg" stays inside the archive, as "x.jpg").
    static func clean(_ path: String) -> String {
        ArchivePath.parts(path).filter { $0 != "." && $0 != ".." }.joined(separator: "/")
    }

    static func error(_ code: Int32, passwordAsked: Bool) -> ArchiveError {
        switch code {
        case 22, 24: return .needsPassword
        case 12 where passwordAsked: return .needsPassword
        case 11: return .unreadable(String(localized: "out of memory"))
        case 12: return .unreadable(String(localized: "damaged data"))
        case 13: return .unreadable(String(localized: "damaged archive"))
        case 14: return .unreadable(String(localized: "unknown format"))
        case 15: return .unreadable(String(localized: "can't open the file"))
        case 18: return .unreadable(String(localized: "read error"))
        default: return .unreadable(String(localized: "UnRAR error \(Int(code))"))
        }
    }
}

/// ZIP, 7z and tar (gzipped or not) through the system's libarchive. ZIP is
/// read by its central directory; without one (a download still in progress,
/// a split archive) front to back, as tar always is.
struct LibArchiveReader: ArchiveReader {
    let volumes: [URL]
    let format: ArchiveFormat
    /// The volumes, when the archive lies inside another one.
    var parts: [ArchivePart] = []
    /// The code pages names without the UTF-8 flag are read in.
    var encodings: [LegacyEncoding] = LibArchiveReader.legacyEncodings

    /// libarchive converts entry names (7z's UTF-16, ZIP's UTF-8 flag) into
    /// the locale's character set; the app's is plain ASCII unless set, and
    /// a name with "Ü" would then be lost. Set for the reading thread only.
    nonisolated(unsafe) private static let utf8 = newlocale(LC_CTYPE_MASK, "UTF-8", nil)

    func walk(password: String?, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool {
        let previous = uselocale(Self.utf8)
        defer { uselocale(previous) }
        let seekable = format == .zip && max(volumes.count, parts.count) == 1
        // A download still in progress (a torrent client writes its pieces
        // in any order): read to its end, it still isn't whole
        let partial = volumes.contains { DownloadName.isPartial($0.lastPathComponent) }
        do {
            return try walk(seekable: seekable, password: password, partial: partial, listOnly: listOnly, visit)
        } catch ArchiveError.unreadable(let reason) where seekable {
            // No central directory (still downloading): front to back
            do { return try walk(seekable: false, password: password, partial: partial, listOnly: listOnly, visit) }
            catch ArchiveError.unreadable { throw ArchiveError.unreadable(reason) }
        }
    }

    private func walk(seekable: Bool, password: String?, partial: Bool, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool {
        guard let archive = sb_archive_read_new() else { throw ArchiveError.unreadable(String(localized: "out of memory")) }
        defer { sb_archive_read_free(archive) }
        switch format {
        case .zip where seekable: sb_archive_read_support_format_zip_seekable(archive)
        case .zip:                sb_archive_read_support_format_zip_streamable(archive)
        case .tar:
            sb_archive_read_support_format_tar(archive)
            sb_archive_read_support_filter_gzip(archive)
        default:                  sb_archive_read_support_format_7zip(archive)
        }
        // Every entry as it is in the archive: libarchive on macOS otherwise
        // takes the AppleDouble files (a ZIP's under "__MACOSX/", a tar's
        // "._x") for the other entries' extra data and doesn't list them
        // (what is shown is `HiddenFiles`'s to say)
        if format == .zip { sb_archive_read_set_format_option(archive, "zip", "mac-ext", nil) }
        if format == .tar { sb_archive_read_set_format_option(archive, "tar", "mac-ext", nil) }
        if let password { sb_archive_read_add_passphrase(archive, password) }
        let input = parts.isEmpty ? nil : try PartsInput(parts)
        defer { withExtendedLifetime(input) {} }
        // What the archive around it failed with, else what libarchive says
        func error() -> ArchiveError { input?.failure ?? Self.error(archive) }
        let opened: Int32
        if let input {
            opened = input.open(archive)
        } else {
            let paths = volumes.map { strdup($0.path) }
            defer { paths.forEach { free($0) } }
            var names: [UnsafePointer<CChar>?] = paths.map { UnsafePointer($0) } + [nil]
            opened = names.withUnsafeMutableBufferPointer { sb_archive_read_open_filenames(archive, $0.baseAddress, 1 << 20) }
        }
        guard opened == SB_ARCHIVE_OK else { throw error() }
        var buffer = [UInt8](repeating: 0, count: 256 << 10)
        var seen = 0
        while true {
            var entry: OpaquePointer?
            let r = sb_archive_read_next_header(archive, &entry)
            if r == SB_ARCHIVE_EOF { return !partial }
            guard r == SB_ARCHIVE_OK || r == SB_ARCHIVE_WARN, let entry else {
                if let failure = input?.failure, failure != .incomplete { throw failure }
                if seen > 0 { return false }   // ends early: a partial download
                throw error()
            }
            seen += 1
            // A tar's hard link: listed with the entry whose data it has (a
            // read gets it through that one)
            let source = sb_archive_entry_hardlink(entry).map { RarReader.clean(Self.legacyName(Data(bytes: $0, count: strlen($0)), encodings: encodings)) }
            // A symbolic link's data is the path it points to: nothing to show
            if sb_archive_entry_filetype(entry) & mode_t(SB_AE_IFMT) == mode_t(SB_AE_IFLNK) || source?.isEmpty == true || (source != nil && !listOnly) {
                if sb_archive_read_data_skip(archive) < SB_ARCHIVE_WARN { return false }
                continue
            }
            let name = Self.name(of: entry, encodings: encodings)
            let isDirectory = (sb_archive_entry_filetype(entry) & mode_t(SB_AE_IFMT)) == mode_t(SB_AE_IFDIR) || name.hasSuffix("/")
            let item = ArchiveItem(path: RarReader.clean(name), isDirectory: isDirectory,
                                   // Not stored in the header (a ZIP written with data descriptors, read as a stream)
                                   size: source == nil && sb_archive_entry_size_is_set(entry) != 0 ? sb_archive_entry_size(entry) : -1,
                                   modified: { let t = sb_archive_entry_mtime(entry); return t > 0 ? Date(timeIntervalSince1970: TimeInterval(t)) : nil }(),
                                   encrypted: sb_archive_entry_is_encrypted(entry) != 0, source: source)
            switch visit(item) {
            case .stop:
                return true
            case .skip:
                if sb_archive_read_data_skip(archive) < SB_ARCHIVE_WARN { return false }
            case .read(let sink, let done):
                var failure: ArchiveError?
                var stopped = false
                while !stopped {
                    let n = buffer.withUnsafeMutableBytes { sb_archive_read_data(archive, $0.baseAddress, $0.count) }
                    if n == 0 { break }
                    if n < 0 { failure = error(); break }
                    stopped = !buffer.withUnsafeBytes { sink(UnsafeRawBufferPointer(rebasing: $0[..<n])) }
                }
                // In a download still in progress, data that fails is data
                // that hasn't arrived (zeros where a piece is missing): the
                // walk ends there, it isn't whole
                if partial, case .unreadable? = failure { failure = .incomplete }
                done(failure)
                if stopped { return true }
                if failure == .incomplete { return false }
            }
        }
    }

    /// An entry's name: UTF-8 where the archive says so or the bytes are
    /// valid UTF-8; else a ZIP name in a legacy code page (no UTF-8 flag:
    /// Windows' Explorer and 7-Zip write the system's OEM code page),
    /// read in the OEM code page of the user's language, else CP437, so
    /// distinct names stay distinct.
    static func name(of entry: OpaquePointer, encodings: [LegacyEncoding] = legacyEncodings) -> String {
        if let utf8 = sb_archive_entry_pathname_utf8(entry), let name = String(validatingCString: utf8) { return name }
        guard let raw = sb_archive_entry_pathname(entry) else { return "" }
        return legacyName(Data(bytes: raw, count: strlen(raw)), encodings: encodings)
    }

    static func legacyName(_ bytes: Data, encodings: [LegacyEncoding] = legacyEncodings) -> String {
        if let name = String(data: bytes, encoding: .utf8) { return name }
        for encoding in encodings {
            if let name = encoding.decode(bytes) { return name }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The code pages tried for names, by the system's first language.
    static let legacyEncodings = legacyEncodings(for: Locale.preferredLanguages.first ?? "en")

    /// The Windows code pages tried for names in a language (a BCP 47
    /// tag): the OEM code page Windows has for it (`oemCodePage`), then
    /// CP437, the ZIP format's own (APPNOTE 6.3.10, D.1 and D.2), which
    /// reads any byte. CP720 is the app's own table (`CP720`).
    static func legacyEncodings(for tag: String) -> [LegacyEncoding] {
        let oem = oemCodePage(for: tag)
        return (oem == 437 ? [437] : [oem, 437]).compactMap { page in
            // GB 18030 for 936: it holds every name CP936 can write
            LegacyEncoding(windowsCodePage: page == 936 ? 54936 : page)
        }
    }

    /// The OEM code page Windows gives a language (a BCP 47 tag), from
    /// Microsoft's locale data as .NET ships it (`IcuLocaleData.cs`,
    /// `NameIndexToNumericData`), by language, its script where that
    /// changes it, and for English its region; 437 for a language Windows
    /// gives none or gives 437.
    static func oemCodePage(for tag: String) -> UInt32 {
        let language = Locale(identifier: tag).language
        guard let code = language.languageCode?.identifier else { return 437 }
        if code == "en" {
            return language.region.map { englishLatin1Regions.contains($0.identifier) } == true ? 850 : 437
        }
        if let script = language.script?.identifier, let page = oemCodePages["\(code)-\(script)"] { return page }
        return oemCodePages[code] ?? 437
    }

    /// The OEM code pages other than 437 by language, and by language and
    /// script where the script changes it (a tag without a script takes the
    /// script `Locale` gives it: "sr" is Cyrillic, "uz" Latin, "zh-TW"
    /// Traditional).
    static let oemCodePages: [String: UInt32] = {
        var pages: [String: UInt32] = [
            "el": 737, "he": 862, "th": 874, "ja": 932, "zh": 936, "zh-Hant": 950, "ko": 949, "vi": 1258,
            "sr-Cyrl": 855, "bs-Cyrl": 855, "az-Cyrl": 866, "uz-Cyrl": 866, "mn-Mong": 437,
            // Windows' "ku" is Central Kurdish in Arabic script (macOS: "ckb";
            // its "ku" is Kurmanji in Latin script); Sindhi in Devanagari has none
            "ku-Arab": 720, "pa-Arab": 720, "pa-Aran": 720, "tzm-Arab": 720, "sd-Deva": 437,
        ]
        let groups: [UInt32: [String]] = [
            720: ["ar", "ckb", "fa", "prs", "sd", "ug", "ur"],
            775: ["et", "lt", "lv"],
            850: ["af", "arn", "bin", "br", "ca", "co", "cy", "da", "de", "dsb", "es", "eu", "ff", "fi", "fo", "fr", "fy",
                  "ga", "gd", "gl", "gn", "gsw", "hsb", "ibb", "id", "is", "it", "jv", "kl", "kr", "lb", "moh", "ms", "nb",
                  "nl", "nn", "no", "nso", "oc", "pap", "pt", "quc", "quz", "rm", "se", "sma", "smj", "smn", "sms", "sv",
                  "tn", "tzm", "wo", "xh", "zu"],
            852: ["bs", "cs", "hr", "hu", "pl", "ro", "sk", "sl", "sq", "sr", "tk"],
            857: ["az", "tr", "uz"],
            866: ["ba", "be", "bg", "ky", "mk", "mn", "ru", "sah", "tg", "tt", "uk"],
        ]
        for (page, languages) in groups { for language in languages { pages[language] = page } }
        return pages
    }()

    /// The regions whose English has OEM code page 850 on Windows (the rest,
    /// the United States among them, 437).
    static let englishLatin1Regions: Set<String> = [
        "001", "029", "AG", "AI", "AS", "AU", "BB", "BE", "BM", "BS", "BW", "BZ", "CA", "CC", "CK", "CM", "CX", "DM", "ER",
        "FJ", "FK", "FM", "GB", "GD", "GG", "GH", "GI", "GM", "GU", "GY", "HK", "ID", "IE", "IM", "IO", "JE", "JM", "KE",
        "KI", "KN", "KY", "LC", "LR", "LS", "MG", "MH", "MO", "MP", "MS", "MT", "MU", "MW", "NA", "NF", "NG", "NR", "NU",
        "NZ", "PG", "PK", "PN", "PR", "PW", "RW", "SB", "SC", "SD", "SH", "SL", "SS", "SX", "SZ", "TC", "TK", "TO", "TT",
        "TV", "TZ", "UG", "UM", "VC", "VG", "VI", "VU", "WS", "ZM",
    ]

    static func error(_ archive: OpaquePointer) -> ArchiveError {
        let message = sb_archive_error_string(archive).map { String(cString: $0) } ?? String(localized: "unknown error")
        let lower = message.lowercased()
        if lower.contains("passphrase") { return .needsPassword }
        if lower.contains("encrypt") { return .encryptionUnsupported }
        if lower.contains("truncated") { return .incomplete }
        return .unreadable(message)
    }
}

// MARK: - Passwords

/// The passwords that opened protected archives, all of them, tried on every
/// protected archive (most recently used first). Kept in the login keychain;
/// UI tests keep them in their own preferences, unit tests in memory.
final class PasswordStore: @unchecked Sendable {
    private let lock = NSLock()
    /// nil: the store can't be read now (a locked keychain, access denied),
    /// which is not the same as no passwords.
    private let load: () -> [String]?
    /// Writes the list; false when the store refused it.
    private let save: ([String]) -> Bool
    private var cached: [String]?
    /// `cached` isn't in the store yet (the store refused it): written
    /// again on the next change or remember.
    private var unstored = false
    /// Passwords that opened something while the store couldn't be read:
    /// used, and written into the stored list once it can be read.
    private var unsaved: [String] = []
    /// When reading the store last failed: asked again only after a while
    /// (every index build asks; a keychain that refuses must not be asked
    /// for each archive).
    private var failedAt: Date?
    private let retryAfter: TimeInterval

    init(load: @escaping () -> [String]?, save: @escaping ([String]) -> Bool, retryAfter: TimeInterval = 60) {
        self.load = load
        self.save = save
        self.retryAfter = retryAfter
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        // A list the store refused (passwords forgotten while the keychain
        // was locked) is written again here too, after a while: else they
        // could come back at the next launch
        if unstored, let cached, let storedAt, Date().timeIntervalSince(storedAt) >= retryAfter { store(cached) }
        return unsaved + (cached ?? []).filter { !unsaved.contains($0) }
    }

    /// A password that opened an archive: first in line from now on.
    func remember(_ password: String) {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        guard var list = cached else {
            unsaved.removeAll { $0 == password }
            unsaved.insert(password, at: 0)
            return
        }
        if list.first == password {
            if unstored { store(list) }
            return
        }
        list.removeAll { $0 == password }
        list.insert(password, at: 0)
        cached = list
        store(list)
    }

    /// Writes the list; one the store refuses is written again later.
    /// Called with the lock held.
    private func store(_ list: [String]) {
        unstored = !save(list)
        storedAt = Date()
    }
    /// When the list was last written (or tried).
    private var storedAt: Date?

    /// Reads the store once (again after a failure, after a while); what was
    /// kept unsaved meanwhile goes into it. Called with the lock held.
    private func loadIfNeeded() {
        guard cached == nil else { return }
        if let failedAt, Date().timeIntervalSince(failedAt) < retryAfter { return }
        guard let loaded = load() else { failedAt = Date(); return }
        failedAt = nil
        guard !unsaved.isEmpty else { cached = loaded; return }
        let merged = unsaved + loaded.filter { !unsaved.contains($0) }
        unsaved = []
        cached = merged
        store(merged)
    }

    /// One password goes (the walkthrough's sample archive's, unless it was
    /// saved before the walkthrough).
    func forget(_ password: String) {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        unsaved.removeAll { $0 == password }
        guard var list = cached, list.contains(password) else { return }
        list.removeAll { $0 == password }
        cached = list
        store(list)
    }

    /// Every saved password goes (Settings): archives that need one ask again.
    func forgetAll() {
        lock.lock(); defer { lock.unlock() }
        unsaved = []
        cached = []
        failedAt = nil
        store([])
    }

    /// How many are saved (Settings).
    var count: Int { all.count }

    static func memory() -> PasswordStore {
        let box = Box()
        return PasswordStore(load: { box.list }, save: { box.list = $0; return true })
    }
    private final class Box { var list: [String] = [] }

    static func defaults(_ defaults: UserDefaults, key: String = "archivePasswords") -> PasswordStore {
        PasswordStore(load: { defaults.stringArray(forKey: key) ?? [] }, save: { defaults.set($0, forKey: key); return true })
    }

    static let keychainService = "art.haushoppe.schnellbild.archive-passwords"

    static func keychain() -> PasswordStore {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                                      kSecAttrService: keychainService, kSecAttrAccount: "all"]
        return PasswordStore(load: {
            var found: CFTypeRef?
            var search = query
            search[kSecReturnData] = true
            let status = SecItemCopyMatching(search as CFDictionary, &found)
            if status == errSecItemNotFound { return [] }
            guard status == errSecSuccess, let data = found as? Data,
                  let list = try? JSONDecoder().decode([String].self, from: data) else { return nil }
            return list
        }, save: { list in
            guard let data = try? JSONEncoder().encode(list) else { return false }
            let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            guard status == errSecItemNotFound else { return status == errSecSuccess }
            var item = query
            item[kSecValueData] = data
            item[kSecAttrLabel] = "Schnellbild archive passwords"
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        })
    }
}

// MARK: - The store

/// What the app knows about each archive: its entries (read once per
/// version of the file, kept while the app runs), the password that opens
/// it, and the reads waiting for it. Reads of one archive are served in one
/// pass front to back, in the archive's order: a solid RAR is unpacked once
/// for all the thumbnails asked for, not once per thumbnail.
final class ArchiveStore: @unchecked Sendable {
    static let shared = ArchiveStore()

    private let lock = NSLock()
    private var _passwords = PasswordStore.memory()
    var passwords: PasswordStore {
        get { lock.lock(); defer { lock.unlock() }; return _passwords }
        set { lock.lock(); _passwords = newValue; lock.unlock() }
    }

    /// One archive's entries. Its `var`s are set once, before the index is
    /// published under the store's lock; after that it is only read.
    final class Index: @unchecked Sendable {
        /// Read to the end (false: a partial download, or a missing volume).
        let complete: Bool
        /// Read in part: the last file read, whose data may run past what
        /// is there (every file before it is whole: the reader got past it).
        var cutOff: String?
        let password: String?
        /// Reaching a file unpacks all before it (solid RAR, 7z): a pass
        /// keeps the pictures it unpacks on the way.
        var solid = false
        /// Read only in part, or one of several volumes: its other files
        /// can change without the first one changing (a missing volume
        /// arrives), so the folder's date is part of its version.
        var watchesFolder = false
        /// Read only in part, or one of several volumes: its other volumes'
        /// versions when read. A volume still being written under its final
        /// name changes neither the first volume nor the folder.
        fileprivate var volumes: [(path: String, version: FileVersion?)] = []
        /// The reader it was read with (a ZIP's volumes found once).
        var reader: ArchiveReader?
        /// The archive file's path and version: the byte cache's keys (the
        /// index of the same version read again finds its bytes; a new
        /// version of the file never gets an old one's).
        let bytesKey: String
        /// Entries by their folder ("" for the top), folders implied by
        /// the paths included.
        let children: [String: [ArchiveItem]]
        let byPath: [String: ArchiveItem]
        /// About what it takes in memory (`ArchiveStore.keptIndexBytes`):
        /// its paths, and `entryBytes` an entry for the rest.
        let bytes: Int
        /// What all its files unpack to, as far as it says.
        let unpacked: Int64
        /// An entry in both dictionaries, with the heads of its strings.
        private static let entryBytes = 256

        init(items: [ArchiveItem], complete: Bool, password: String?, bytesKey: String) {
            self.password = password
            self.bytesKey = bytesKey
            var byPath: [String: ArchiveItem] = [:]
            var whole = complete
            // The bytes of the paths held: a deep path implies a folder for
            // every level, each its own path (32 000 levels of "a/" in one
            // 64 KB name would be 1 GB of them)
            var pathBytes = 0
            // Every entry, "__MACOSX/" too: what is listed is `HiddenFiles`'s to say
            entries: for var item in items where !item.path.isEmpty {
                // (a tar's hard link says no size: its data's)
                if item.size < 0, let source = item.source { item.size = byPath[source]?.size ?? -1 }
                // Held to the same limits as the entries, the rest is left out
                if byPath.count >= ArchiveStore.indexLimit || pathBytes > ArchiveStore.indexPathBytes { whole = false; break }
                if byPath[item.path] == nil { pathBytes += item.path.utf8.count }
                if byPath[item.path] == nil || item.isDirectory { byPath[item.path] = item }
                // The folders above it, which archives often don't list
                var folder = ArchivePath.parent(item.path)
                while !folder.isEmpty, byPath[folder] == nil {
                    pathBytes += folder.utf8.count
                    if pathBytes > ArchiveStore.indexPathBytes { whole = false; break entries }
                    byPath[folder] = ArchiveItem(path: folder, isDirectory: true, size: 0, modified: item.modified, encrypted: false)
                    folder = ArchivePath.parent(folder)
                }
            }
            self.complete = whole
            unpacked = byPath.values.reduce(0) { $0.addingReportingOverflow(max(0, $1.source == nil ? $1.size : 0)).partialValue }
            self.byPath = byPath
            bytes = byPath.values.reduce(0) { $0 + $1.path.utf8.count + ($1.source?.utf8.count ?? 0) + Self.entryBytes }
            var children: [String: [ArchiveItem]] = [:]
            for item in byPath.values {
                children[ArchivePath.parent(item.path), default: []].append(item)
            }
            self.children = children
        }
    }

    /// One archive's state: read and changed under the store's lock, its
    /// files read on its own queue.
    private final class Archive: @unchecked Sendable {
        let queue: DispatchQueue
        var version: Version?
        /// The containing folder's date when the index was read.
        var folderDate: Date?
        var index: Index?
        /// The version no remembered password opened, and the passwords then.
        var failed: (version: Version?, passwords: [String])?
        var pending: [String: [(id: UUID, continuation: CheckedContinuation<Data, Error>)]] = [:]
        var passRunning = false
        /// Its index holds a password forgotten while it was being read:
        /// read again (and asked for) when next asked for.
        var forgotten = false
        var lastUse = 0
        /// When its index's other volumes were last looked at.
        var volumesChecked = Date.distantPast
        init(path: String) { queue = DispatchQueue(label: "archive \(path)", qos: .userInitiated) }
    }

    /// Size and date of the archive file: a new version (a download that
    /// grew) is read again.
    fileprivate struct FileVersion: Equatable {
        let size: Int64
        let modified: Date?
        init?(_ url: URL) {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            size = Int64(values.fileSize ?? 0)
            modified = values.contentModificationDate
        }
    }

    /// What an index was read from: a file on disk, or an entry of another
    /// archive as that one's index had it (read again with it).
    private struct Version: Equatable {
        var file: FileVersion?
        var outer: Index?
        static func == (a: Version, b: Version) -> Bool { a.file == b.file && a.outer === b.outer }
    }

    /// An archive inside another one: that one's index, and its entry there.
    struct Nest {
        let index: Index
        let item: ArchiveItem
    }

    private static func folderDate(of url: URL) -> Date? {
        (try? url.deletingLastPathComponent().resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private var archives: [String: Archive] = [:]
    private var uses = 0
    /// Archives kept with their index; the ones not used longest (and idle) go.
    private static let keptArchives = 200
    /// The most the kept indexes take together (`Index.bytes`): one index
    /// at its own limits, or hundreds of ordinary archives; the archive
    /// just read keeps its index whatever it takes. Lowered by tests.
    nonisolated(unsafe) static var keptIndexBytes = 512 << 20

    /// Forgets the saved passwords, and the archives a password opened:
    /// they ask again when opened next. One being read keeps its index for
    /// the reads under way and reads it again when next asked for; an
    /// index being built meanwhile neither keeps nor saves its password
    /// (`forgets`).
    func forgetPasswords() {
        passwords.forgetAll()
        lock.lock()
        forgets += 1
        for (key, archive) in archives where archive.index?.password != nil {
            if archive.pending.isEmpty && !archive.passRunning { archives[key] = nil } else { archive.forgotten = true }
        }
        lock.unlock()
    }

    /// How often the passwords were forgotten: an index built across a
    /// forget doesn't remember the password it found.
    private var forgets = 0

    /// Its index read again when next asked for (not while being read): its
    /// folder was opened to the app, so the volumes beside it can be read now.
    func forgetIndex(of url: URL) {
        let key = BrowserModel.canonicalPath(url)
        lock.lock(); defer { lock.unlock() }
        guard let archive = archives[key], archive.pending.isEmpty, !archive.passRunning else { return }
        archives[key] = nil
    }

    private func archive(_ url: URL) -> Archive {
        let key = BrowserModel.canonicalPath(url)
        lock.lock(); defer { lock.unlock() }
        uses += 1
        if let found = archives[key] { found.lastUse = uses; return found }
        let made = Archive(path: key)
        made.lastUse = uses
        archives[key] = made
        dropUnused(besides: made)
        return made
    }

    /// Drops idle archives, the ones not used longest first, until at most
    /// `keptArchives` are left and their indexes take at most
    /// `keptIndexBytes` (read again when next asked for). Called with the
    /// lock held.
    private func dropUnused(besides kept: Archive) {
        var count = archives.count
        var bytes = archives.values.reduce(0) { $0 + ($1.index?.bytes ?? 0) }
        guard count > Self.keptArchives || bytes > Self.keptIndexBytes else { return }
        let idle = archives.filter { $0.value.pending.isEmpty && !$0.value.passRunning && $0.value !== kept }
        for (key, archive) in idle.sorted(by: { $0.value.lastUse < $1.value.lastUse }) {
            guard count > Self.keptArchives || bytes > Self.keptIndexBytes else { break }
            // One without an index takes no room, only a place
            if count <= Self.keptArchives, archive.index == nil { continue }
            archives[key] = nil
            count -= 1
            bytes -= archive.index?.bytes ?? 0
        }
    }

    /// What the file is, by its first bytes (comics are often named .cbr
    /// although they are ZIPs, and the other way round); else by its name.
    static func format(of url: URL) -> ArchiveFormat? {
        sniffedFormat(url) ?? ArchiveName.format(of: url.lastPathComponent)
    }

    /// `parts`: its volumes, when it lies inside another archive.
    static func reader(for url: URL, format: ArchiveFormat? = nil, parts: [ArchivePart] = []) -> ArchiveReader? {
        if let format, !parts.isEmpty {
            return format == .rar ? RarReader(url: url, parts: parts) : LibArchiveReader(volumes: [], format: format, parts: parts)
        }
        guard let format = format ?? Self.format(of: url) else { return nil }
        // UnRAR and libarchive open the further volumes by name with a
        // plain open(2), which waits for ever on a FIFO: every volume must
        // be a regular file (`RegularFile`), else the archive isn't read
        // (the RAR shim checks the names UnRAR itself derives, volume by
        // volume: those of an "x.cbr" are others)
        switch format {
        case .rar:
            ArchiveName.openVolumes(of: url)
            guard ArchiveName.allFiles(of: url).allSatisfy(RegularFile.canRead) else { return nil }
            return RarReader(url: url)
        case .zip, .sevenZip, .tar:
            let volumes = ArchiveName.volumes(of: url)
            guard volumes.allSatisfy(RegularFile.canRead) else { return nil }
            return LibArchiveReader(volumes: volumes, format: format)
        }
    }

    /// The format a file's signature says, if it says one.
    /// Only a regular file is read (`RegularFile`: a FIFO is refused, not
    /// waited on); waits on the disk.
    static func sniffedFormat(_ url: URL) -> ArchiveFormat? {
        RegularFile.head(of: url, count: headSize).flatMap(format(in:))
    }

    /// The first bytes `format(in:)` looks at: tar's mark lies at 257.
    static let headSize = 512

    /// Whether a file starts as gzip does (a ".tar.gz": reaching an entry
    /// unpacks all before it).
    static func isGzip(_ head: Data) -> Bool { head.starts(with: [0x1F, 0x8B]) }

    /// The format the first bytes of a file show (gzip's say nothing about
    /// what is packed: a ".tar.gz" goes by its name). A RAR volume after the
    /// first isn't an archive of its own (it is read through the first),
    /// when the bytes reach far enough to say so (`isLaterRarVolume`).
    static func format(in head: Data) -> ArchiveFormat? {
        guard head.count >= 4 else { return nil }
        let bytes = [UInt8](head.prefix(6))
        if bytes.starts(with: [0x52, 0x61, 0x72, 0x21]) { return isLaterRarVolume(head) ? nil : .rar }   // "Rar!"
        if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) || bytes.starts(with: [0x50, 0x4B, 0x07, 0x08]) { return .zip }   // "PK"
        if bytes.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZip }
        if head.dropFirst(257).starts(with: Data("ustar".utf8)) { return .tar }
        return nil
    }

    /// Whether a RAR's first bytes show a volume after the first, by its
    /// headers as UnRAR decides (`arcread.cpp`, `archive.cpp`), not by its
    /// name: so "Holiday.part2.rar" that is an archive of its own opens.
    /// RAR 5: the main header's volume flag with a volume number other than
    /// 0 (`MHFL_VOLUME`, `MHFL_VOLNUMBER`). RAR 1.5 to 4: the main header's
    /// volume flag without `MHD_FIRSTVOLUME` and the first file header
    /// continuing from the volume before (`LHD_SPLIT_BEFORE`: only archives
    /// with encrypted headers state `MHD_FIRSTVOLUME` for certain). False
    /// where the bytes don't say (they end before, an archive comment comes
    /// first, RAR 5's headers are encrypted).
    static func isLaterRarVolume(_ head: Data) -> Bool {
        let bytes = [UInt8](head)
        let rar4: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        let rar5: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        if bytes.starts(with: rar5) {
            var at = 8 + 4  // the header's CRC32
            func vint() -> UInt64? {
                var value: UInt64 = 0
                for shift in stride(from: 0, to: 70, by: 7) {
                    guard at < bytes.count else { return nil }
                    let byte = bytes[at]
                    at += 1
                    value |= UInt64(byte & 0x7F) << UInt64(shift)
                    if byte & 0x80 == 0 { return value }
                }
                return nil
            }
            guard vint() != nil, vint() == 1, let flags = vint() else { return false }   // size, type: main
            if flags & 0x0001 != 0 { guard vint() != nil else { return false } }         // HFL_EXTRA: its size
            if flags & 0x0002 != 0 { guard vint() != nil else { return false } }         // HFL_DATA: its size
            guard let archiveFlags = vint(), archiveFlags & 0x0001 != 0, archiveFlags & 0x0002 != 0,
                  let number = vint() else { return false }
            return number != 0
        }
        guard bytes.starts(with: rar4), bytes.count >= 7 + 7 else { return false }
        func u16(_ offset: Int) -> Int { Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 }
        // Main header: CRC 2, type 1 (0x73), flags 2, size 2
        guard bytes[9] == 0x73 else { return false }
        let mainFlags = u16(10)
        guard mainFlags & 0x0001 != 0, mainFlags & 0x0100 == 0 else { return false }
        // Encrypted headers (3.0 and later) state the first volume
        if mainFlags & 0x0080 != 0 { return true }
        let file = 7 + u16(12)
        guard file + 5 <= bytes.count, bytes[file + 2] == 0x74 else { return false }   // HEAD_FILE
        return u16(file + 3) & 0x0001 != 0
    }

    // MARK: Index

    /// The archive's entries, read once per version of the file. `password`
    /// is one the user just typed: tried first, and remembered when it opens
    /// the archive. Throws `.needsPassword` when no password opens it.
    /// `nest`: where it lies, when that is inside another archive (`place(of:)`).
    func index(of url: URL, in nest: Nest? = nil, trying password: String? = nil) async throws -> Index {
        let archive = archive(url)
        // Known: at once, not behind an unpacking pass on the archive's
        // queue; the look at the file and its folder off Swift's threads
        // (a share that stalls would hold them)
        if password == nil, let known = await Blocking.run(.userInitiated, { self.current(archive, url: url, version: Self.version(of: url, in: nest)) }) {
            return known
        }
        // Given up while passwords are tried (a tile scrolled away): the
        // trying ends, which can unpack a solid archive's large entries
        let stop = WalkStop()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                archive.queue.async {
                    continuation.resume(with: Result { try self.indexOnQueue(archive, url: url, in: nest, trying: password, stop: { stop.isSet }) })
                }
            }
        } onCancel: { stop.set() }
    }

    private static func version(of url: URL, in nest: Nest?) -> Version {
        nest.map { Version(outer: $0.index) } ?? Version(file: FileVersion(url))
    }

    private func indexOnQueue(_ archive: Archive, url: URL, in nest: Nest?, trying typed: String?, stop: @escaping () -> Bool) throws -> Index {
        if stop() { throw CancellationError() }
        lock.lock()
        let forgetsBefore = forgets
        lock.unlock()
        let version = Self.version(of: url, in: nest)
        if typed == nil, let known = current(archive, url: url, version: version) { return known }
        let folderDate = Self.folderDate(of: url)
        let head: Data?
        var parts: [ArchivePart] = []
        if let nest {
            parts = self.parts(of: url, in: nest)
            head = try parts.first?.head(count: Self.headSize, stop: stop)
        } else {
            // Only a regular file: the readers would wait for ever for the
            // writer of a FIFO named like an archive
            _ = try RegularFile.open(url)
            head = RegularFile.head(of: url, count: Self.headSize)
        }
        guard let format = head.flatMap(Self.format(in:)) ?? ArchiveName.format(of: url.lastPathComponent),
              let reader = Self.reader(for: url, format: format, parts: parts) else {
            throw ArchiveError.unreadable(String(localized: "unknown format"))
        }
        let gzipped = format == .tar && head.map(Self.isGzip) == true
        let remembered = passwords.all
        // No remembered password opened this version of the file: not tried
        // again until a password is typed or another is remembered
        lock.lock()
        let failedBefore = typed == nil && archive.failed.map { $0.version == version && $0.passwords == remembered } == true
        lock.unlock()
        if failedBefore { throw ArchiveError.needsPassword }
        // A password just typed is the only one tried; else none first, then
        // every remembered one.
        let candidates: [String?] = typed.map { [$0] } ?? ([nil] + remembered.map(Optional.some))
        for candidate in candidates {
            var items: [ArchiveItem] = []
            var capped = false
            var stopped = false
            let complete: Bool
            do {
                // Never more than `indexLimit` entries or `indexPathBytes` of
                // their paths: a header flood would fill memory; the archive
                // then counts as read in part
                var pathBytes = 0
                complete = try reader.walk(password: candidate, listOnly: true) { item in
                    // Nobody waits for it any more (a ".tar.gz" is unpacked
                    // to its end for its list)
                    if stop() { stopped = true; return .stop }
                    // (a hard link's or copy's source too: kept with it)
                    pathBytes += item.path.utf8.count + (item.source?.utf8.count ?? 0)
                    guard items.count < Self.indexLimit, pathBytes <= Self.indexPathBytes else { capped = true; return .stop }
                    items.append(item)
                    // (gzip: skipping unpacks too, and doesn't ask on the way)
                    return gzipped && !item.isDirectory && item.source == nil ? .read(sink: { _ in !stop() }, done: { _ in }) : .skip
                } && !capped
            } catch ArchiveError.needsPassword {
                continue   // the names are encrypted: the next password
            }
            if stopped || stop() { throw CancellationError() }
            var password = candidate
            // (not hard links or copies: their data is another entry's)
            let protected = items.filter { $0.encrypted && !$0.isDirectory && $0.source == nil }
            // libarchive can't decrypt 7z: no password would help
            if !protected.isEmpty, format == .sevenZip {
                throw ArchiveError.encryptionUnsupported
            }
            // Encrypted data: the password that unpacks a protected file with
            // something in it (an empty one opens with any password). One
            // whose password is checked before its data (RAR5) is tried up to
            // its first bytes, the first such; else the whole of one: in a
            // solid archive the first (reaching a later one unpacks all
            // before it), else the smallest. RAR4 has no check value, a wrong
            // password shows only by the checksum at the end of a file.
            // As the walk just now opened the archive
            let flags = (reader as? RarReader)?.flags.current ?? (solid: false, volume: false)
            let solid = format == .sevenZip || flags.solid || gzipped
            // Read only in part (still downloading, a volume missing): the
            // last file read may run past what is there; every file before
            // it is whole and tells a password right or wrong
            let lastRead = !complete && !capped ? items.last(where: { !$0.isDirectory && $0.source == nil })?.path : nil
            let whole = protected.filter { $0.path != lastRead }
            let candidates = whole.isEmpty ? protected : whole
            let filled = candidates.filter { $0.size > 0 }
            if let probe = filled.first(where: \.passwordChecked)
                ?? (solid ? filled.first : filled.min(by: { $0.size < $1.size })) ?? candidates.first {
                let tries: [String] = candidate.map { [$0] } ?? remembered
                var cutOff = false
                guard let working = try tries.first(where: {
                    let result = Self.probe(reader, probe, with: $0, solid: solid, stop: stop)
                    // Ended on the way: it says nothing about the password
                    if stop() { throw CancellationError() }
                    if result == .cutOff { cutOff = true }
                    return result == .opens
                }) else {
                    // The probe's data not all there: it fails the right
                    // password as it fails a wrong one. Not kept as failed:
                    // read again once more of it is there. With nothing
                    // tried the password is asked for
                    if cutOff || (!tries.isEmpty && probe.path == lastRead) { throw ArchiveError.incomplete }
                    if candidate == nil {   // all were tried
                        lock.lock(); archive.failed = (version, remembered); lock.unlock()
                        throw ArchiveError.needsPassword
                    }
                    continue
                }
                password = working
            }
            // The passwords forgotten meanwhile: this one isn't saved, and
            // the index is read (and the password asked for) again next time
            lock.lock()
            let forgotten = forgets != forgetsBefore && password != nil
            lock.unlock()
            if let password, !forgotten { passwords.remember(password) }
            let index = Index(items: items, complete: complete, password: password,
                              bytesKey: nest.map { "\($0.index.bytesKey)/\($0.item.path)" }
                                ?? "\(BrowserModel.canonicalPath(url))|\(version.file?.size ?? 0)|\(version.file?.modified?.timeIntervalSince1970 ?? 0)")
            index.solid = solid
            index.reader = reader
            if !complete, !capped { index.cutOff = items.last(where: { !$0.isDirectory && $0.source == nil })?.path }
            // (one inside another archive changes only with that one: `Version`)
            index.watchesFolder = nest == nil && (!complete || flags.volume || ((reader as? LibArchiveReader)?.volumes.count ?? 1) > 1)
            if index.watchesFolder {
                let others = format == .rar ? ArchiveName.allFiles(of: url) : (reader as? LibArchiveReader)?.volumes ?? []
                index.volumes = others.filter { $0.path != url.path }.map { ($0.path, FileVersion(URL(fileURLWithPath: $0.path))) }
            }
            lock.lock()
            archive.index = index
            archive.version = version
            archive.folderDate = folderDate
            archive.failed = nil
            archive.forgotten = forgotten
            dropUnused(besides: archive)
            lock.unlock()
            return index
        }
        // Encrypted names no remembered password opens
        if typed == nil { lock.lock(); archive.failed = (version, remembered); lock.unlock() }
        throw ArchiveError.needsPassword
    }

    /// The index read for this version of the file, if still good. For an
    /// archive read only in part or in volumes, also the folder must be as
    /// it was: a volume added, finished or replaced changes the folder, not
    /// the first volume.
    private func current(_ archive: Archive, url: URL, version: Version) -> Index? {
        lock.lock()
        let index = archive.index, matches = archive.version == version && !archive.forgotten, folderDate = archive.folderDate
        lock.unlock()
        guard let index, matches else { return nil }
        if index.watchesFolder, Self.folderDate(of: url) != folderDate { return nil }
        // The other volumes at most every two seconds: an entry read asks
        // for the index each time, and a share answers each look slowly
        if !index.volumes.isEmpty {
            lock.lock()
            let due = Date().timeIntervalSince(archive.volumesChecked) >= 2
            if due { archive.volumesChecked = Date() }
            lock.unlock()
            if due, index.volumes.contains(where: { FileVersion(URL(fileURLWithPath: $0.path)) != $0.version }) {
                // Dropped, so the next look reads it again too
                lock.lock()
                if archive.index === index { archive.index = nil }
                lock.unlock()
                return nil
            }
        }
        return index
    }

    /// Whether `password` unpacks `probe`: its first bytes when the
    /// password is checked before the data, else all of it.
    static func opens(_ reader: ArchiveReader, _ probe: ArchiveItem, with password: String?) -> Bool {
        Self.probe(reader, probe, with: password) == .opens
    }

    enum ProbeResult { case opens, refused, cutOff }

    /// What unpacking `probe` with `password` says: it opens, it is refused,
    /// or the data ends first (a download, a missing volume), which tells
    /// nothing about the password. `solid` and `stop` as for `readEntry`;
    /// stopped, the result means nothing.
    static func probe(_ reader: ArchiveReader, _ probe: ArchiveItem, with password: String?, solid: Bool = false,
                      stop: @escaping () -> Bool = { false }) -> ProbeResult {
        guard let password else { return .refused }
        do {
            switch try reader.readEntry(probe.path, password: password, solid: solid, stop: stop,
                                        sink: { _ in !probe.passwordChecked && !stop() }) {
            case nil: return .opens
            case .incomplete?: return .cutOff
            default: return .refused
            }
        } catch ArchiveError.incomplete {
            return .cutOff
        } catch {
            return .refused
        }
    }

    // MARK: Archives inside archives

    /// How many archives inside each other are opened, the one on disk not
    /// counted: a file crafted to hold itself would never end.
    static let deepest = 4
    /// The most unpacked for a tile's previews: a larger archive inside
    /// another one, or a larger ".tar.gz", shows them once it was opened.
    nonisolated(unsafe) static var tileLimit: Int64 = 128 << 20

    /// Where a path through archives leads: the innermost archive on it, its
    /// index, and the path inside that one ("" for its top).
    struct Place {
        let archive: URL
        let inner: String
        let index: Index
        /// How many archives lie around it.
        let depth: Int

        /// Whether an entry is an archive that opens like a folder.
        func opens(_ item: ArchiveItem) -> Bool {
            depth < ArchiveStore.deepest && !item.isDirectory
                && ArchiveName.format(of: (item.path as NSString).lastPathComponent) != nil
        }
    }

    /// Follows `url` through the archives on it. `password` as for `index`,
    /// for the archive that needs one. `forTile`: only what a tile may take
    /// (`tileLimit`), else it throws `.tooLarge`.
    func place(of url: URL, trying password: String? = nil, forTile: Bool = false) async throws -> Place {
        guard let (first, path) = ArchivePath.split(url) else { throw ArchiveError.notFound }
        var archive = first, inner = path, nest: Nest?, depth = 0
        while true {
            if forTile {
                let (url, nest) = (archive, nest)
                guard await Blocking.run(.userInitiated, { self.isQuickToList(url, in: nest) }) else { throw ArchiveError.tooLarge }
            }
            let index: Index
            let waits = forTile && nest != nil
            if waits { await tileTurns.take() }
            defer { if waits { tileTurns.give() } }
            do {
                index = try await self.index(of: archive, in: nest)
            } catch ArchiveError.needsPassword where password != nil {
                index = try await self.index(of: archive, in: nest, trying: password)
            }
            let place = Place(archive: archive, inner: inner, index: index, depth: depth)
            guard let (item, rest) = Self.archive(on: inner, in: place) else { return place }
            nest = Nest(index: index, item: item)
            archive.appendPathComponent(item.path, isDirectory: false)
            inner = rest
            depth += 1
        }
    }

    /// Archives inside archives are unpacked for tiles two at a time: a
    /// folder's worth at once would hold gigabytes.
    private let tileTurns = Turns(2)

    /// Whether a walk through many folders (a slideshow, the Atlas) leaves
    /// this archive out: listing it would unpack more than a tile may
    /// (`tileLimit`), and showing each picture of it as much again. Opened
    /// itself it is listed, and from then on part of the walks.
    func isTooLargeToWalk(_ url: URL) async -> Bool {
        do { _ = try await place(of: url, forTile: true); return false }
        catch ArchiveError.tooLarge { return true }
        catch { return false }
    }

    /// The first archive a path inside an archive runs through, and what
    /// of the path lies in it.
    private static func archive(on inner: String, in place: Place) -> (item: ArchiveItem, rest: String)? {
        let parts = ArchivePath.parts(inner)
        for i in parts.indices where ArchiveName.format(of: String(parts[i])) != nil {
            if let item = place.index.byPath[parts[...i].joined(separator: "/")], place.opens(item) {
                return (item, parts[(i + 1)...].joined(separator: "/"))
            }
        }
        return nil
    }

    /// The name of the archive on `url` that no password opens (the outer
    /// one or one inside it): what the password is asked for.
    func lockedArchive(on url: URL) async -> String? {
        guard let (first, path) = ArchivePath.split(url) else { return nil }
        var at = first
        for part in [""] + ArchivePath.parts(path).map(String.init) {
            if !part.isEmpty { at.appendPathComponent(part, isDirectory: false) }
            do { _ = try await place(of: at) }
            catch ArchiveError.needsPassword { return at.lastPathComponent }
            catch { return nil }
        }
        return nil
    }

    /// Whether an archive's list costs little enough for a tile: known, or
    /// at most `tileLimit` to unpack for it. Waits on the disk.
    private func isQuickToList(_ url: URL, in nest: Nest?) -> Bool {
        // (a solid outer one unpacks what lies before it too)
        if let nest, nest.item.size >= 0, (nest.index.solid ? max(nest.index.unpacked, nest.item.size) : nest.item.size) <= Self.tileLimit { return true }
        if nest == nil {
            guard ArchiveName.format(of: url.lastPathComponent) == .tar, let size = FileVersion(url)?.size, size > Self.tileLimit,
                  RegularFile.head(of: url, count: 2).map(Self.isGzip) == true else { return true }
        }
        return current(archive(url), url: url, version: Self.version(of: url, in: nest)) != nil
    }

    /// The volumes of an archive inside another one, found among the files
    /// beside it there, the first one (or the only) at the front of a RAR's.
    private func parts(of url: URL, in nest: Nest) -> [ArchivePart] {
        let folder = url.deletingLastPathComponent()
        var beside: [String: ArchiveItem] = [:]
        for item in nest.index.children[ArchivePath.parent(nest.item.path)] ?? [] where !item.isDirectory {
            beside[(item.path as NSString).lastPathComponent] = item
        }
        let files = beside.keys.map { folder.appendingPathComponent($0, isDirectory: false) }
        let found = ArchiveName.allFiles(of: url, among: files).compactMap { beside[$0.lastPathComponent] }
        return (found.isEmpty ? [nest.item] : found).compactMap { ArchivePart($0, in: nest.index, kept: wholeParts) }
    }

    /// Archives inside archives, unpacked whole (`ArchivePart.wholeLimit`),
    /// by the outer index and path; the system empties it when memory runs short.
    private let wholeParts: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 256 << 20
        return cache
    }()

    // MARK: Reading

    /// An entry's data. Requests for one archive are served together, in
    /// one pass in the archive's order.
    func data(of url: URL) async throws -> Data {
        let place = try await place(of: url)
        let archiveURL = place.archive, inner = place.inner, index = place.index
        guard let listed = index.byPath[inner], !listed.isDirectory,
              // A hard link or file copy reads its source's data
              let item = listed.source.map({ index.byPath[$0] }) ?? listed, !item.isDirectory else { throw ArchiveError.notFound }
        if let cached = bytes.object(forKey: Self.bytesKey(index, item.path)) { return cached as Data }
        // A picture is read into memory whole: a stated size beyond any
        // picture (a zip bomb) isn't unpacked at all
        if item.size > Self.largestRead { throw ArchiveError.tooLarge }
        let archive = archive(archiveURL)
        // A request given up (a tile scrolled away) leaves the line: the
        // pass doesn't unpack it for nobody
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                // Given up before it got here: `onCancel` found nothing to take out
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                archive.pending[item.path, default: []].append((id, continuation))
                let start = !archive.passRunning
                archive.passRunning = true
                lock.unlock()
                if start { archive.queue.async { self.servePending(archive, url: archiveURL, index: index) } }
            }
        } onCancel: {
            lock.lock()
            let mine = archive.pending[item.path]?.first { $0.id == id }
            archive.pending[item.path]?.removeAll { $0.id == id }
            if archive.pending[item.path]?.isEmpty == true { archive.pending[item.path] = nil }
            lock.unlock()
            mine?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Passes front to back until nothing is waiting. A pass serves what is
    /// waiting when it gets to it; a request for an entry the pass has
    /// already gone by waits for the next pass.
    private func servePending(_ archive: Archive, url: URL, index: Index) {
        guard let reader = index.reader ?? Self.reader(for: url) else {
            lock.lock()
            let waiting = Array(archive.pending.keys)
            archive.passRunning = false
            lock.unlock()
            for path in waiting { finish(archive, path, .failure(ArchiveError.unreadable(String(localized: "unknown format")))) }
            return
        }
        while true {
            lock.lock()
            if archive.pending.isEmpty { archive.passRunning = false; lock.unlock(); return }
            lock.unlock()
            // Answered in this pass; gone by without being read; the pass
            // ended on purpose (nothing more waiting, an entry too large)
            var served = Set<String>()
            var passed = Set<String>()
            var ended = false
            // Paths this pass has met: a later entry whose name cleans to
            // one of them is a duplicate the index left out (it keeps the
            // first), never read or kept under that path
            var met = Set<String>()
            func waiting(for path: String) -> (this: Bool, any: Bool) {
                lock.lock(); defer { lock.unlock() }
                return (archive.pending[path] != nil, archive.pending.keys.contains { !served.contains($0) })
            }
            let walked = Result {
                try reader.walk(password: index.password, listOnly: false) { item in
                    let (wanted, anyLeft) = waiting(for: item.path)
                    guard anyLeft else { ended = true; return .stop }
                    if item.isDirectory { met.insert(item.path); return .skip }
                    // Past an entry not read: in a solid archive that unpacks
                    // it all the same, so its bytes are dropped as they come,
                    // and the pass ends inside it once nothing waits any more
                    func pass() -> ArchiveVisit {
                        guard index.solid else { return .skip }
                        return .read(sink: { _ in
                            if waiting(for: item.path).any { return true }
                            ended = true
                            return false
                        }, done: { _ in })
                    }
                    guard met.insert(item.path).inserted else { return pass() }
                    let key = Self.bytesKey(index, item.path)
                    // In a solid archive the pictures on the way are unpacked
                    // anyway: kept for the next request (paging through a comic)
                    let keep = !wanted && index.solid && item.size > 0 && item.size < Self.keptEntryLimit
                        && BrowserModel.mediaKind(of: URL(fileURLWithPath: item.path, isDirectory: false)) == .image && self.bytes.object(forKey: key) == nil
                    guard wanted || keep else { passed.insert(item.path); return pass() }
                    if wanted, item.size > Self.largestRead {
                        served.insert(item.path)
                        self.finish(archive, item.path, .failure(ArchiveError.tooLarge))
                        return pass()
                    }
                    let limit = wanted ? Self.largestRead : Self.keptEntryLimit
                    var data = Data()
                    if item.size > 0 { data.reserveCapacity(Int(min(item.size, limit))) }
                    var dropped = false   // nobody wants it any more: its bytes go
                    var tooLarge = false
                    var chunks = 0
                    return .read(sink: { bytes in
                        chunks += 1
                        // Every few MB: still wanted? (a tile scrolled away)
                        if dropped || chunks % 16 == 0 {
                            let now = waiting(for: item.path)
                            if !now.any { ended = true; return false }
                            if wanted, !now.this { dropped = true; data = Data() }
                        }
                        if dropped { return true }
                        data.append(contentsOf: bytes)
                        if Int64(data.count) > limit {
                            // More than the archive said, or no size said
                            if wanted { tooLarge = true; ended = true; return false }
                            dropped = true; data = Data()
                        }
                        return true
                    }, done: { failure in
                        self.unpacked?(item.path)
                        if tooLarge {
                            served.insert(item.path)
                            self.finish(archive, item.path, .failure(ArchiveError.tooLarge))
                            return
                        }
                        if dropped || ended { passed.insert(item.path); return }
                        if failure == nil, data.count < Self.keptEntryLimit {
                            self.bytes.setObject(data as NSData, forKey: key, cost: data.count)
                        }
                        // A picture kept on the way that was asked for meanwhile
                        // (its request missed the cache while it was unpacked) is
                        // answered here; one asked for after this look gets the
                        // next pass
                        guard wanted || waiting(for: item.path).this else { passed.insert(item.path); return }
                        served.insert(item.path)
                        self.finish(archive, item.path, failure.map { .failure($0) } ?? .success(data))
                    })
                }
            }
            // Ended on purpose: what still waits gets the next pass
            if ended { continue }
            // Waiting for an entry the pass never met: not there (the
            // archive ended early, or doesn't have it). Entries it went by
            // before they were asked for get the next pass.
            lock.lock()
            let unreached = archive.pending.keys.filter { !served.contains($0) && !passed.contains($0) }
            lock.unlock()
            for path in unreached {
                let failure: ArchiveError
                switch walked {
                case .failure(let error as ArchiveError): failure = error
                case .failure(let error): failure = .unreadable(error.localizedDescription)
                case .success(let complete): failure = complete ? .notFound : .incomplete
                }
                finish(archive, path, .failure(failure))
            }
        }
    }

    /// Entries read lately (pictures, up to 32 MB each), by index and path;
    /// the system empties it when memory runs short.
    private let bytes: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 256 << 20
        return cache
    }()
    private static let keptEntryLimit: Int64 = 32 << 20
    /// The most read into memory for one entry: beyond any camera's picture
    /// (a 100-megapixel RAW is about 200 MB); more is a decompression bomb
    /// or not a picture.
    static let largestRead: Int64 = 256 << 20
    /// The most entries an archive's index holds (with the folders their
    /// paths imply); the rest of a larger one is left out, as of an archive
    /// read in part. Lowered by tests.
    nonisolated(unsafe) static var indexLimit = 1_000_000
    /// The most bytes of paths an archive's index holds, the folders the
    /// paths imply included: a million entries of 250 bytes each. Lowered
    /// by tests.
    nonisolated(unsafe) static var indexPathBytes = 256 << 20

    private static func bytesKey(_ index: Index, _ path: String) -> NSString {
        "\(index.bytesKey)/\(path)" as NSString
    }

    /// Called on the archive's queue after a pass unpacked an entry, before
    /// it answers or keeps it (tests: a request arriving just then).
    var unpacked: ((String) -> Void)?

    /// Whether a read of this entry is waiting (tests).
    func isWaiting(for url: URL) -> Bool {
        guard let (archiveURL, inner) = ArchivePath.split(url) else { return false }
        let archive = archive(archiveURL)
        lock.lock(); defer { lock.unlock() }
        return archive.pending[inner] != nil
    }

    private func finish(_ archive: Archive, _ path: String, _ result: Result<Data, Error>) {
        lock.lock()
        let waiting = archive.pending.removeValue(forKey: path) ?? []
        lock.unlock()
        waiting.forEach { $0.continuation.resume(with: result) }
    }

    // MARK: For the grid

    /// A folder of an archive: its folders and media files as grid entries,
    /// and its other files. An archive in it is a folder too, down to
    /// `deepest` archives inside each other.
    /// Hidden entries (a name starting with a dot, "__MACOSX") only while
    /// `showingHidden` (`HiddenFiles`); then every entry.
    func listing(in url: URL, trying password: String? = nil,
                 showingHidden shown: Bool = HiddenFiles.shown) async throws -> FolderListing {
        guard ArchivePath.split(url) != nil else { return FolderListing() }
        let place = try await place(of: url, trying: password)
        let archiveURL = place.archive, index = place.index
        var listing = FolderListing()
        listing.incomplete = !index.complete
        for item in index.children[place.inner] ?? [] {
            guard HiddenFiles.lists(archivePath: (item.path as NSString).lastPathComponent, shown: shown) else { continue }
            if let entry = Self.entry(for: item, in: place) {
                listing.entries.append(entry)
            } else {
                listing.others.append(OtherFile(url: archiveURL.appendingPathComponent(item.path, isDirectory: false), byteSize: item.knownSize))
            }
        }
        // A split archive's later volumes belong to its tile, as on disk
        let names = Set(listing.entries.filter(\.isArchive).map { $0.name.lowercased() })
        if !names.isEmpty {
            listing.others.removeAll { ArchiveName.firstVolumeNames(of: $0.name).contains { names.contains($0.lowercased()) } }
        }
        listing.others.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return listing
    }

    /// Whether a photo or video lies at any depth below a folder of an
    /// archive (a folder tile's emptiness); stops at the first. An archive
    /// in it counts as holding something, as in a folder on disk.
    func hasMedia(below url: URL) async throws -> Bool {
        guard ArchivePath.split(url) != nil else { return false }
        let place = try await place(of: url, forTile: true)
        var found = false
        Self.files(of: place.index, below: place.inner) { item in
            found = Self.kind(of: item) != nil || place.opens(item)
            return !found
        }
        return found
    }

    /// The first `limit` pictures at any depth below a folder of an archive,
    /// in path order (a folder tile's previews: archives often hold one
    /// folder at the top). Not videos: they'd be unpacked. Only the first
    /// few are kept while looking, not every one sorted. Pictures only inside
    /// archives in it: the first archive's.
    func pictures(below url: URL, limit: Int) async throws -> [URL] {
        guard ArchivePath.split(url) != nil else { return [] }
        let place = try await place(of: url, forTile: true)
        let archiveURL = place.archive
        var first: [String] = []
        var archive: String?
        Self.files(of: place.index, below: place.inner) { item in
            if place.opens(item), archive.map({ item.path.localizedStandardCompare($0) == .orderedAscending }) ?? true { archive = item.path }
            guard Self.kind(of: item) == .image else { return true }
            if first.count == limit {
                guard let last = first.last, item.path.localizedStandardCompare(last) == .orderedAscending else { return true }
                first.removeLast()
            }
            let at = first.firstIndex { item.path.localizedStandardCompare($0) == .orderedAscending } ?? first.count
            first.insert(item.path, at: at)
            return true
        }
        if first.isEmpty, let archive {
            return try await pictures(below: archiveURL.appendingPathComponent(archive, isDirectory: true), limit: limit)
        }
        return first.map { archiveURL.appendingPathComponent($0, isDirectory: false) }
    }

    /// The files at any depth below `inner`, hidden ones and those in hidden
    /// folders only while shown, until `visit` returns false.
    private static func files(of index: Index, below inner: String, _ visit: (ArchiveItem) -> Bool) {
        let shown = HiddenFiles.shown
        var folders = [inner]
        while let folder = folders.popLast() {
            for item in index.children[folder] ?? [] {
                guard HiddenFiles.lists(archivePath: (item.path as NSString).lastPathComponent, shown: shown) else { continue }
                if !item.isDirectory, !visit(item) { return }
                if index.children[item.path] != nil { folders.append(item.path) }
            }
        }
    }

    /// (by the name alone: a URL built without asking the file system whether it is a folder)
    private static func kind(of item: ArchiveItem) -> GridEntry.Kind? {
        BrowserModel.mediaKind(of: URL(fileURLWithPath: item.path, isDirectory: false))
    }

    /// Names `matcher` takes, at any depth below a folder of an archive;
    /// hidden ones and those in hidden folders only while shown.
    func matches(below url: URL, matching matcher: NameMatcher) async throws -> [GridEntry] {
        guard ArchivePath.split(url) != nil else { return [] }
        let place = try await place(of: url)
        let index = place.index, inner = place.inner
        let shown = HiddenFiles.shown
        return index.byPath.values.compactMap { item in
            guard !Task.isCancelled, let below = ArchivePath.remainder(of: item.path, below: inner),
                  HiddenFiles.lists(archivePath: below, shown: shown),
                  matcher.matches((item.path as NSString).lastPathComponent) else { return nil }
            return Self.entry(for: item, in: place)
        }
    }

    /// A folder, archive or media file of an archive as the grid shows it;
    /// nil for other files.
    private static func entry(for item: ArchiveItem, in place: Place) -> GridEntry? {
        let archive = place.opens(item)
        let itemURL = place.archive.appendingPathComponent(item.path, isDirectory: item.isDirectory || archive)
        if archive {
            var entry = GridEntry(url: itemURL, kind: .folder, modDate: item.modified, byteSize: item.knownSize, archiveInside: true)
            entry.isIncomplete = item.path == place.index.cutOff
            return entry
        }
        if item.isDirectory { return GridEntry(url: itemURL, kind: .folder, modDate: item.modified) }
        guard let kind = BrowserModel.mediaKind(of: itemURL) else { return nil }
        var entry = GridEntry(url: itemURL, kind: kind, modDate: item.modified, byteSize: item.knownSize)
        entry.isIncomplete = item.path == place.index.cutOff
        return entry
    }
}

// MARK: - Media from disk or from an archive

/// Everything here that waits on the disk (the look whether a path runs
/// through an archive, a file's bytes, opening an image source) runs on
/// `Blocking`'s threads: a share that stalls under a grid of tiles would
/// otherwise hold every one of Swift's threads, and the rest of the app's
/// async work with them.
enum MediaData {
    /// A file's bytes, from disk or from inside an archive.
    static func read(_ url: URL) async throws -> Data {
        if ArchivePath.isInside(url), await ArchivePath.readsFromArchive(url) {
            return try await ArchiveStore.shared.data(of: url)
        }
        let reader = fileReader
        return try await Blocking.run(.userInitiated) { try reader(url) }
    }

    /// How a file's bytes are read from disk (tests stand in a disk that stalls).
    nonisolated(unsafe) static var fileReader: @Sendable (URL) throws -> Data = { try readFile($0) }

    /// A regular file's bytes, at most `ArchiveStore.largestRead` of them
    /// (the same limit as inside archives: a multi-gigabyte "picture.svg"
    /// isn't read into memory). Opened without waiting and checked on the
    /// opened file (`RegularFile`): a FIFO (a read would wait for a writer),
    /// a device or a folder named like a picture is refused.
    nonisolated static func readFile(_ url: URL) throws -> Data {
        let file = try RegularFile.open(url)
        let limit = Int(ArchiveStore.largestRead)
        guard file.size <= limit else { throw ArchiveError.tooLarge }
        // At most one byte more than allowed: a file grown meanwhile is refused
        let data = try file.handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw ArchiveError.tooLarge }
        return data
    }

    /// An image source for a picture, from disk or from inside an archive.
    static func imageSource(_ url: URL) async -> CGImageSource? {
        await picture(url)?.source
    }

    /// An image source for a picture and how many bytes it holds in memory
    /// (an archive's entry unpacked whole; 0 for a file on disk, which
    /// ImageIO reads as it needs).
    static func picture(_ url: URL) async -> (source: CGImageSource, inMemory: Int)? {
        // QOI, PCX, RAW formats ImageIO doesn't read: decoded by the app
        if PictureDecoders.decodes(url) { return await PictureDecoders.picture(url) }
        // PostScript, ZIP documents, Netpbm bitmaps: the picture they carry
        if EmbeddedPreview.showsPreview(url) { return await EmbeddedPreview.picture(url) }
        if ArchivePath.isInside(url), await ArchivePath.readsFromArchive(url) {
            guard let data = try? await ArchiveStore.shared.data(of: url),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return (source, data.count)
        }
        // ImageIO reads the file through the descriptor opened and checked
        // here (only a regular file: a FIFO would wait for a writer); one of
        // its RAW formats LibRaw developed in ImageIO's place is that
        // development (`RawDecoder.replacement`)
        let opened = await Blocking.run(.userInitiated) { () -> OnDisk? in
            guard let source = RegularFile.imageSource(url) else { return nil }
            if let developed = RawDecoder.kept(url) { return OnDisk(source: developed) }
            return OnDisk(source: source)
        }
        return opened.map { ($0.source, 0) }
    }

    /// An image source read from disk, handed back from `Blocking`'s thread
    /// (ImageIO's sources may be used from any thread).
    private struct OnDisk: @unchecked Sendable {
        let source: CGImageSource
    }
}
