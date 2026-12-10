import XCTest
import AppKit
import VLCKit
import VLCFrames
@testable import Schnellbild

/// The rows of docs/mapping/B2-vlc.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B2Contracts {
    static let rows: [Contract] = readers + library + mediaOptions + offsets + information + symbols
}

final class B2VLCContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B2Contracts.rows)
    }
}

// MARK: - Inputs built here

private enum Make {
    static let ebml: [UInt8] = [0x1A, 0x45, 0xDF, 0xA3]
    static let asfGUID: [UInt8] = [0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11, 0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C]
    static let mxfKey: [UInt8] = [0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02]

    /// `count` bytes of 0xFF (no sync byte, start code or signature), with
    /// `bytes` placed at their offsets.
    static func head(_ count: Int, _ placed: [(Int, [UInt8])]) -> Data {
        var b = [UInt8](repeating: 0xFF, count: count)
        for (offset, bytes) in placed { b.replaceSubrange(offset..<offset + bytes.count, with: bytes) }
        return Data(b)
    }

    /// As many bytes as `VLCSafety.head` reads.
    static func head(_ placed: [(Int, [UInt8])]) -> Data { head(VLCSafety.headCount, placed) }

    static func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }

    /// Transport stream packets of `size` bytes from `offset`, each with its sync byte.
    static func ts(size: Int, from offset: Int, count: Int = VLCSafety.headCount, packets: Int = 4) -> Data {
        head(count, (0..<packets).map { (offset + $0 * size, [0x47]) })
    }

    /// An MPEG-PS packet: start code, stream id, a 16-bit length and that many bytes.
    static func pes(_ id: UInt8, length: Int) -> [UInt8] {
        [0x00, 0x00, 0x01, id, UInt8(length >> 8), UInt8(length & 0xFF)] + [UInt8](repeating: 0x80, count: length)
    }

    /// An MPEG-2 pack header (14 bytes, no stuffing).
    static let pack: [UInt8] = [0x00, 0x00, 0x01, 0xBA, 0x44, 0x00, 0x04, 0x00, 0x04, 0x01, 0x01, 0x89, 0xC3, 0xF8]

    static func reader(_ head: Data) -> String? {
        VLCSafety.reader(for: URL(fileURLWithPath: "/x/a.xyz"), head: head).map { [$0.demux, $0.ffmpegFormat].compactMap { $0 }.joined(separator: "/") }
    }

    static func reader(ext: String) -> String? {
        VLCSafety.reader(for: URL(fileURLWithPath: "/x/a.\(ext)")).map { [$0.demux, $0.ffmpegFormat].compactMap { $0 }.joined(separator: "/") }
    }

    static func clip(_ name: String) throws -> URL {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Videos") else {
            throw ContractViolation(description: "missing fixture \(name)")
        }
        return url
    }

    private final class Player: @unchecked Sendable {
        let player = VLCMediaPlayer()
    }

    /// Plays a clip (no sound, its pictures to a `VLCFrameOutput`, as the
    /// app plays) until `value` gives something for its media (or 10 s
    /// pass), and what it gave.
    @MainActor
    static func played<T: Sendable>(_ name: String, until value: (VLCMedia) -> T?) async throws -> T? {
        let url = try clip(name)
        let media = VLCMedia(url: url)
        VLCSafety.restrict(media, for: url, head: VLCSafety.head(of: url))
        for option in [":no-audio", ":input-repeat=10"] { media.addOption(option) }
        let held = Player()
        held.player.media = media
        let output = VLCFrameOutput()
        output.attach(to: held.player)
        held.player.play()
        var found: T?
        let end = Date().addingTimeInterval(10)
        while found == nil, Date() < end {
            try await Task.sleep(for: .milliseconds(50))
            found = value(media)
        }
        await Task.detached { held.player.stop() }.value
        return found
    }

    struct SubtitleChoice: Sendable, CustomStringConvertible {
        var chosen: Int?, vlcID: Int?, on: Int?, listed: [Int] = [], language: String?
        var description: String { "chosen \(chosen.map(String.init) ?? "-"), VLC's id \(vlcID.map(String.init) ?? "-"), on \(on.map(String.init) ?? "-"), listed \(listed)" }
    }

    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    /// Plays a clip as the app does with subtitles on: its tracks read
    /// before it plays, the first subtitle track chosen then (as the model
    /// chooses), until VLC has a subtitle track on (10 s at most).
    @MainActor
    static func subtitleChosenBeforePlaying(_ name: String) async throws -> SubtitleChoice {
        let url = try clip(name)
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: true, onStateChange: { _, _ in })
        defer { control.stop() }
        let chosen = Box<Int?>(nil)
        control.onTracksChanged = { control in
            guard chosen.value == nil, let first = control.tracks.subtitles.first else { return }
            chosen.value = first.id
            control.selectSubtitleTrack(first.id)
        }
        control.setVolume(0)
        control.attach(to: NSView())
        var seen = SubtitleChoice()
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            try await Task.sleep(for: .milliseconds(50))
            if let on = control.tracks.subtitleID, let media = control.player.media {
                seen.on = on
                seen.vlcID = chosen.value.flatMap { LibVLCVideo.streamIDs(of: media)[$0] }
                seen.listed = control.tracks.subtitles.map(\.id)
                seen.language = control.tracks.subtitles.first?.language
                break
            }
        }
        seen.chosen = chosen.value
        return seen
    }

    /// The size the media's video track states.
    static func trackSize(_ media: VLCMedia) -> [Int]? {
        let tracks = media.tracksInformation as? [[String: Any]] ?? []
        guard let video = tracks.first(where: { $0[VLCMediaTracksInformationType] as? String == VLCMediaTracksInformationTypeVideo })
        else { return nil }
        return [VLCMediaTracksInformationVideoWidth, VLCMediaTracksInformationVideoHeight].map { (video[$0] as? NSNumber)?.intValue ?? 0 }
    }

    /// The source's examples of each module's demux shortcuts (B2-04 …
    /// B2-17): VLC 3.0.24's `add_shortcut`s and module names.
    static let shortcuts: Set<String> = ["mkv", "ts", "mp4", "avi", "ps", "asf", "ogg", "mpgv", "rawdv", "avformat", "m4v"]
}

// MARK: - 1. Demuxer names, forcing, byte signatures

private let readers: [Contract] = [
    Contract("B2-01", variants: ["content", "extension", "none"]) { variant in
        let first: String?
        switch variant {
        case "content":   first = VLCSafety.options(for: URL(fileURLWithPath: "/x/a.xyz"), head: Make.head([(0, Make.ebml)])).first
        case "extension": first = VLCSafety.options(for: URL(fileURLWithPath: "/x/a.mkv")).first
        default:          first = VLCSafety.options(for: URL(fileURLWithPath: "/x/a.txt"), head: Data("#EXTM3U\n".utf8)).first
        }
        try expect(first, variant == "none" ? ":demux=none" : ":demux=mkv,none", "the input's demux option")
    },
    Contract("B2-02") { _ in
        // A named demux is loaded strict, so forced: one name, never a list
        for ext in BrowserModel.videoExtensions.sorted() {
            let demux = VLCSafety.options(for: URL(fileURLWithPath: "/x/a.\(ext)")).first { $0.hasPrefix(":demux=") } ?? ""
            let names = demux.dropFirst(":demux=".count).split(separator: ",").filter { $0 != "none" }
            try expect(names.count, 1, ".\(ext): readers named")
        }
    },
    Contract("B2-03") { _ in
        for ext in BrowserModel.videoExtensions.sorted() + ["txt"] {
            let demux = VLCSafety.options(for: URL(fileURLWithPath: "/x/a.\(ext)")).first { $0.hasPrefix(":demux=") } ?? ""
            try expect(demux.hasSuffix("=none") || demux.hasSuffix(",none"), ".\(ext): the list ends with none (\(demux))")
        }
    },
    Contract("B2-04") { _ in
        var names: Set<String> = []
        for ext in BrowserModel.videoExtensions { if let reader = VLCSafety.reader(for: URL(fileURLWithPath: "/x/a.\(ext)")) { names.insert(reader.demux) } }
        for name in names { try expect(Make.shortcuts.contains(name), "\(name) is a demux module's shortcut") }
    },
    Contract("B2-05", variants: ["content", "extension"]) { variant in
        if variant == "content" {
            try expect(Make.reader(Make.head([(0, Make.ebml)])), "mkv", "EBML magic at 0")
        } else {
            for ext in ["mkv", "webm"] { try expect(Make.reader(ext: ext), "mkv", ".\(ext)") }
        }
    },
    Contract("B2-06", variants: ["content", "extension"]) { variant in
        guard variant == "content" else {
            for ext in ["ts", "m2ts", "mts", "m2t"] { try expect(Make.reader(ext: ext), "ts", ".\(ext)") }
            return
        }
        for size in [188, 192, 204] {
            for offset in [0, 4, 7, 203] {
                try expect(Make.reader(Make.ts(size: size, from: offset)), "ts", "\(size)-byte packets from \(offset)")
            }
        }
        try expect(Make.reader(Make.ts(size: 188, from: 204)), nil, "no sync byte within the first 204")
        try expect(Make.reader(Make.ts(size: 188, from: 0, packets: 3)), nil, "two further sync bytes: VLC checks three")
        try expect(Make.reader(Make.ts(size: 188, from: 0, count: 612)), nil, "fewer bytes than VLC peeks (613)")
        try expect(Make.reader(Make.ts(size: 188, from: 0, count: 613)), "ts", "as many as VLC peeks")
        var topfield = [UInt8](Make.ts(size: 188, from: 3712))
        topfield.replaceSubrange(0..<7, with: Make.ascii("TFrc") + [0, 0, 0])
        try expect(Make.reader(Data(topfield)), "ts", "after a Topfield header")
    },
    Contract("B2-07", variants: ["content", "extension"]) { variant in
        guard variant == "content" else {
            for ext in ["mp4", "mov", "qt", "3gp", "3g2", "insv", "360"] { try expect(Make.reader(ext: ext), "mp4", ".\(ext)") }
            return
        }
        for box in ["moov", "foov", "moof", "mdat", "udta", "free", "skip", "wide", "uuid", "pnot", "ftyp"] {
            try expect(Make.reader(Make.head(11, [(4, Make.ascii(box))])), "mp4", "first box \(box)")
        }
        try expect(Make.reader(Make.head(10, [(4, Make.ascii("moov"))])), nil, "fewer than VLC's 11 bytes")
        try expect(Make.reader(Make.head(64, [(4, Make.ascii("junk"))])), nil, "another box type")
    },
    Contract("B2-08", variants: ["content", "extension"]) { variant in
        if variant == "content" {
            try expect(Make.reader(Make.head(64, [(4, Make.ascii("ftypf4v "))])), "avformat/mov", "brand f4v")
        } else {
            try expect(Make.reader(ext: "f4v"), "avformat/mov", ".f4v")
        }
    },
    Contract("B2-09", variants: ["content", "extension"]) { variant in
        guard variant == "content" else {
            for ext in ["avi", "divx"] { try expect(Make.reader(ext: ext), "avi", ".\(ext)") }
            return
        }
        for offset in [0, 50, 187] {
            try expect(Make.reader(Make.head(200 + offset, [(offset, Make.ascii("RIFF")), (offset + 8, Make.ascii("AVI "))])), "avi", "RIFF AVI at \(offset)")
        }
        try expect(Make.reader(Make.head([(0, Make.ascii("ON2 ")), (8, Make.ascii("ON2f"))])), "avi", "ON2")
        try expect(Make.reader(Make.head([(188, Make.ascii("RIFF")), (196, Make.ascii("AVI "))])), nil, "at 188: beyond VLC's search")
        try expect(Make.reader(Make.head(199, [(0, Make.ascii("RIFF")), (8, Make.ascii("AVI "))])), nil, "fewer than VLC's 200 bytes")
    },
    Contract("B2-10", variants: ["content", "extension"]) { variant in
        guard variant == "content" else {
            for ext in ["mpg", "mpeg", "vob"] { try expect(Make.reader(ext: ext), "ps", ".\(ext)") }
            return
        }
        try expect(Make.reader(Make.head([(0, Make.pack)])), "ps", "a pack header at 0")
        let pes = Make.pes(0xE0, length: 100) + Make.pes(0xC0, length: 50) + Make.pes(0xE0, length: 10)
        try expect(Make.reader(Make.head([(0, pes)])), "ps", "three PES packets from 0")
        try expect(Make.reader(Make.head([(0, Make.pes(0xE0, length: 100) + Make.pes(0xC0, length: 50))])), nil, "two packets")
        let psmfStart = 120
        var psmf = Make.ascii("PSMF0012") + [UInt8](repeating: 0, count: 92)
        psmf[10] = 0; psmf[11] = UInt8(psmfStart)
        try expect(Make.reader(Make.head([(0, psmf), (psmfStart, pes)])), "ps", "PSMF, its packets where its header says")
        try expect(Make.reader(Make.head([(0, Make.ascii("RIFF")), (8, Make.ascii("CDXA"))])), "ps", "CD-XA")
    },
    Contract("B2-11", variants: ["content", "extension"]) { variant in
        guard variant == "content" else {
            for ext in ["wmv", "asf"] { try expect(Make.reader(ext: ext), "asf", ".\(ext)") }
            return
        }
        try expect(Make.reader(Make.head([(0, Make.asfGUID)])), "asf", "the whole header GUID")
        try expect(Make.reader(Make.head([(0, Array(Make.asfGUID.prefix(8)))])), nil, "its first 8 bytes only")
    },
    Contract("B2-12", variants: ["content", "extension"]) { variant in
        if variant == "content" {
            try expect(Make.reader(Make.head(64, [(0, Make.ascii("FLV"))])), "avformat/flv", "FLV")
        } else {
            try expect(Make.reader(ext: "flv"), "avformat/flv", ".flv")
        }
    },
    Contract("B2-13", variants: ["content", "extension"]) { variant in
        if variant == "content" {
            try expect(Make.reader(Make.head(64, [(0, Make.ascii("OggS"))])), "ogg", "OggS")
        } else {
            for ext in ["ogv", "ogg", "ogm"] { try expect(Make.reader(ext: ext), "ogg", ".\(ext)") }
        }
    },
    Contract("B2-14", variants: ["content", "extension"]) { variant in
        if variant == "content" {
            try expect(Make.reader(Make.head(64, [(0, Make.ascii(".RMF"))])), "avformat/rm", ".RMF")
        } else {
            for ext in ["rm", "rmvb"] { try expect(Make.reader(ext: ext), "avformat/rm", ".\(ext)") }
        }
    },
    Contract("B2-15", variants: ["content", "extension"]) { variant in
        guard variant == "content" else { return try expect(Make.reader(ext: "mxf"), "avformat/mxf", ".mxf") }
        try expect(Make.reader(Make.head([(0, Make.mxfKey)])), "avformat/mxf", "the key at 0")
        try expect(Make.reader(Make.head([(1000, Make.mxfKey)])), "avformat/mxf", "after a run-in")
        try expect(Make.reader(Make.head([(0, Array(Make.mxfKey.prefix(11)))])), nil, "11 of the key's 14 bytes")
        try expect(Make.reader(Make.head([(2048 + 213 - 14, Make.mxfKey)])), nil, "beyond what VLC hands FFmpeg's probe")
    },
    Contract("B2-16", variants: ["extension"]) { _ in
        for ext in ["m2v", "m1v"] { try expect(Make.reader(ext: ext), "mpgv", ".\(ext)") }
    },
    Contract("B2-17", variants: ["extension"]) { _ in
        try expect(Make.reader(ext: "dv"), "rawdv", ".dv")
    },
    Contract("B2-18") { _ in
        // The FFmpeg format names given, each one FFmpeg 8.1.2's demuxers name
        var formats: Set<String> = []
        for ext in BrowserModel.videoExtensions {
            if let format = VLCSafety.reader(for: URL(fileURLWithPath: "/x/a.\(ext)"))?.ffmpegFormat { formats.insert(format) }
        }
        try expect(formats, ["mov", "flv", "rm", "mxf"], "FFmpeg formats")
        try expect(VLCSafety.options(for: URL(fileURLWithPath: "/x/a.flv")).contains(":avformat-format=flv"), "the format is passed")
    },
    Contract("B2-19", variants: ["content", "extension"]) { variant in
        if variant == "content" {
            let head = try XCTUnwrap(VLCSafety.head(of: try Make.clip("clip.m4v")))
            try expect(VLCSafety.reader(for: URL(fileURLWithPath: "/x/clip.m4v"), head: head)?.demux, "mp4", "an MP4 named .m4v")
        } else {
            try expect(Make.reader(ext: "m4v"), "m4v", ".m4v as VLC's table")
        }
    },
    Contract("B2-20") { _ in
        // The demux restriction doesn't reach stream filters: the playlist and
        // adaptive modules are left out of the build
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Scripts/build_vlckit_lgpl.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        guard let list = text.range(of: #"UNNEEDED_MODULES="[^"]*""#, options: .regularExpression) else {
            throw ContractViolation(description: "no UNNEEDED_MODULES in build_vlckit_lgpl.sh")
        }
        let modules = Set(text[list].dropFirst("UNNEEDED_MODULES=\"".count).dropLast().split(whereSeparator: \.isWhitespace).map(String.init))
        for module in ["libplaylist_plugin", "libadaptive_plugin"] { try expect(modules.contains(module), "\(module) left out") }
    },
]

// MARK: - 2. Library options

private let library: [Contract] = [
    Contract("B2-21") { _ in
        let defaults = TestDefaults.make("b2-21")
        defaults.set(["--sout=#http{dst=:8080/x}"], forKey: "VLCParams")
        VLCSafety.forgetInjectedOptions(in: defaults)
        try expect(defaults.stringArray(forKey: "VLCParams") ?? [], VLCSafety.libraryOptions, "VLCParams")
    },
    Contract("B2-22") { _ in
        try expect(VLCSafety.libraryOptions, ["--play-and-pause", "--no-color", "--no-video-title-show", "--verbose=4", "--no-sout-keep",
                                              "--vout=macosx", "--text-renderer=freetype", "--extraintf=macosx_dialog_provider",
                                              "--audio-resampler=soxr"], "-[VLCLibrary _defaultOptions] on macOS")
    },
    Contract("B2-23") { _ in
        let declared: Set<String> = ["play-and-pause", "color", "video-title-show", "verbose", "sout-keep", "vout", "text-renderer",
                                     "extraintf", "audio-resampler"]
        for option in VLCSafety.libraryOptions {
            var name = String(option.dropFirst(2).prefix { $0 != "=" })
            if name.hasPrefix("no-") { name = String(name.dropFirst(3)) }
            try expect(declared.contains(name), "\(option) is declared by VLC's core")
        }
    },
]

// MARK: - 3. Media options

/// The names of media options VLC 3.0.24 declares (`add_bool`, `add_integer`,
/// `add_string`, `add_float`, `add_module` in the files B2-24 … B2-34 cite).
private let declaredMediaOptions: Set<String> = [
    "demux", "avformat-format", "sub-autodetect-file", "mkv-preload-local-dir", "mkv-use-chapter-codec", "play-and-pause",
    "codec", "sub-track-id", "sub-track", "start-time", "audio", "spu", "avcodec-threads", "avcodec-skip-idct", "avcodec-skiploopfilter",
    "deinterlace", "avi-index",
]

private func optionName(_ option: String) -> String {
    var name = String(option.dropFirst().prefix { $0 != "=" })
    if name.hasPrefix("no-"), !declaredMediaOptions.contains(name) { name = String(name.dropFirst(3)) }
    return name
}

private let mediaOptions: [Contract] = [
    Contract("B2-24", variants: ["app", "thumbnail"]) { variant in
        var options = VLCSafety.options(for: URL(fileURLWithPath: "/x/a.flv"))
        let app = await MainActor.run { VLCPlaybackControl.mediaOptions }
        options += variant == "app"
            ? app + [VLCPlaybackControl.softwareDecoder, VLCPlaybackControl.subtitleTrack(2),
                     VLCPlaybackControl.subtitleChannel(0), VLCPlaybackControl.startTime(1.5)]
            : VLCFrameGrab.options + [VLCFrameGrab.startTime(lengthMs: 10_000)]
        for option in options { try expect(declaredMediaOptions.contains(optionName(option)), "\(option): an option VLC declares") }
    },
    Contract("B2-25") { _ in
        try expect(VLCSafety.options(for: URL(fileURLWithPath: "/x/a.mkv")).contains(":no-sub-autodetect-file"), "no subtitle files picked up")
    },
    Contract("B2-26") { _ in
        try expect(VLCSafety.options(for: URL(fileURLWithPath: "/x/a.mkv")).contains(":no-mkv-preload-local-dir"), "no folder walk")
    },
    Contract("B2-27") { _ in
        try expect(VLCSafety.options(for: URL(fileURLWithPath: "/x/a.mkv")).contains(":no-mkv-use-chapter-codec"), "no chapter codecs")
    },
    Contract("B2-28", variants: ["app", "thumbnail"]) { variant in
        let app = await MainActor.run { VLCPlaybackControl.mediaOptions }
        let options = variant == "app" ? app : VLCFrameGrab.options
        try expect(options.contains(":no-play-and-pause"), "play-and-pause off per input")
    },
    Contract("B2-29") { _ in
        // Only "none" and "any" are keywords; "avcodec" is the module's name
        try expect(VLCPlaybackControl.softwareDecoder, ":codec=avcodec,any", "the decoder list")
    },
    Contract("B2-30") { _ in
        let list = VLCPlaybackControl.softwareDecoder.split(separator: "=").last?.split(separator: ",").map(String.init) ?? []
        try expect(list.first, "avcodec", "FFmpeg's decoders first")
    },
    Contract("B2-31") { _ in
        // FFmpeg refuses the text subtitle formats: the list goes on to VLC's own decoders
        let list = VLCPlaybackControl.softwareDecoder.split(separator: "=").last?.split(separator: ",").map(String.init) ?? []
        try expect(list.last, "any", "every other decoder after FFmpeg's")
    },
    Contract("B2-32") { _ in
        // A transport stream whose Teletext subtitles are VLC's stream 0x101
        // (its PID), number 1 in the track list: chosen before playing by the
        // list's number, it opens on, and while playing the player's id names
        // the track the list describes
        let seen = try await Make.subtitleChosenBeforePlaying("teletext.ts")
        try expect(seen.chosen != nil, "a subtitle track read before playing")
        try expect(seen.vlcID != seen.chosen, "VLC's id and the track list's number differ (\(seen))")
        try expect(seen.on, seen.vlcID, "the track on is the one chosen, by VLC's id")
        try expect(seen.listed, seen.vlcID.map { [$0] } ?? [], "the player's list by VLC's ids")
        try expect(seen.language, "en", "the track named from the track list (its \"eng\", as a two-letter code)")
        try expect(VLCPlaybackControl.subtitleChannel(0), ":sub-track=0", "sub-track")
        try expect(VLCPlaybackControl.subtitleTrack(0x101), ":sub-track-id=257", "sub-track-id")
    },
    Contract("B2-33", variants: ["app", "thumbnail"]) { variant in
        let option = variant == "app" ? VLCPlaybackControl.startTime(1.5) : VLCFrameGrab.startTime(lengthMs: 1_000)
        let value = option.dropFirst(":start-time=".count)
        try expect(value.allSatisfy { $0.isNumber || $0 == "." }, "\(option): digits and a point, as us_atof reads")
        try expect(Double(value), variant == "app" ? 1.5 : 0.3, "seconds")
    },
    Contract("B2-34", variants: ["thumbnail"]) { _ in
        try expect(VLCFrameGrab.options, [":no-audio", ":no-spu", ":no-play-and-pause", ":avcodec-threads=1", ":avcodec-skip-idct=4",
                                          ":avcodec-skiploopfilter=3", ":deinterlace=-1", ":avi-index=3"], "the grab's options")
    },
    Contract("B2-35") { _ in
        // osd is read on the vout, whose parent is the player: set there
        try expect(LibVLCVideo.hideMessages(of: VLCMediaPlayer()), "osd set on the player")
    },
    Contract("B2-36") { _ in
        // VLCMediaParseLocal = 0x00, VLCMediaFetchLocal = 0x02 (VLCMedia.h)
        try expect(await MainActor.run { VLCPlaybackControl.parseOptions.rawValue }, 0, "parse local, no fetch")
    },
]

// MARK: - 4. Struct offsets

private let offsets: [Contract] = [
    Contract("B2-37") { _ in
        let url = try Make.clip("clip.mkv")
        try expect(LibVLCVideo.inputItemURI(of: VLCMedia(url: url)), url.absoluteString, "p_input_item at 0x58")
    },
    Contract("B2-38", variants: ["file", "stream"]) { variant in
        let media = variant == "file" ? VLCMedia(url: try Make.clip("clip.mkv")) : VLCMedia(stream: InputStream(data: Data()))
        let uri = LibVLCVideo.inputItemURI(of: media)
        try expect(uri != nil, "\(variant): the shared library's instance at 0x68 (\(uri ?? "nil"))")
    },
]

// MARK: - 5. Stream information names

private let information: [Contract] = [
    Contract("B2-39") { _ in
        try expect(LibVLCVideo.colourKeys, ["Color transfer function", "Color primaries", "Color space", "Max. luminance",
                                            "Min. luminance", "Primary R", "Primary G", "Primary B", "White point", "MaxCLL", "MaxFALL"],
                   "English keys")
    },
    Contract("B2-40") { _ in
        // A transport stream: VLC numbers its streams by its own counter, the
        // track list carries that number, the category is found by it
        // (its PID as VLC's own id, "Original ID"); the decoder states the size
        let found = try await Make.played("clip.ts") { LibVLCVideo.resolution(of: $0).map { _ in true } }
        try expect(found == true, "the video's information found under its number")
    },
    Contract("B2-41") { _ in
        // "Video resolution" and "Buffer dimensions", each "%ux%u"
        let sizes = try await Make.played("clip.mkv") { media in
            LibVLCVideo.resolution(of: media).map { stated in
                [[stated.visible.width, stated.visible.height], stated.buffer.map { [$0.width, $0.height] } ?? [], Make.trackSize(media) ?? []]
            }
        }
        try expect(sizes?[0], sizes?[2], "Video resolution: the track's visible size")
        try expect(sizes?[1].count, 2, "Buffer dimensions")
    },
    Contract("B2-42", variants: ["bt709", "bt2020", "p3"]) { variant in
        let name = ["bt709": "ITU-R BT.709", "bt2020": "ITU-R BT.2020", "p3": "DCI/P3 D65"][variant] ?? ""
        let colour = VideoColour(information: ["Color transfer function": "SMPTE ST2084 (PQ)", "Color primaries": name])
        let expected: VideoColour.Primaries = variant == "bt709" ? .bt709 : variant == "bt2020" ? .bt2020 : .p3
        try expect(colour?.primaries == expected, "\(name) → \(variant)")
    },
    Contract("B2-43", variants: ["pq", "hlg"]) { variant in
        let name = variant == "pq" ? "SMPTE ST2084 (PQ)" : "Hybrid Log-Gamma"
        let colour = VideoColour(information: ["Color transfer function": name])
        try expect(colour?.transfer == (variant == "pq" ? .pq : .hlg), "\(name) → \(variant)")
    },
    Contract("B2-44") { _ in
        let limited = VideoColour(information: ["Color transfer function": "SMPTE ST2084 (PQ)", "Color space": "ITU-R BT.2020 Limited Range"])
        try expect(limited?.matrix2020 == true && limited?.fullRange == false, "BT.2020, limited")
        let full = VideoColour(information: ["Color transfer function": "ITU-R BT.709", "Color space": "ITU-R BT.709 Full Range"])
        try expect(full?.matrix2020 == false && full?.fullRange == true, "BT.709, full")
    },
    Contract("B2-45") { _ in
        let colour = VideoColour(information: hdr10)
        try expect(colour?.masteringDisplay.map { [UInt8]($0.suffix(8)) },
                   [0x00, 0x98, 0x96, 0x80, 0x00, 0x00, 0x00, 0x32], "1000.0000 and 0.0050 cd/m² in 0.0001 cd/m²")
    },
    Contract("B2-46") { _ in
        // Kept: VLC states each value / 50000 with 4 decimals; the code takes them as stated
        let colour = VideoColour(information: hdr10)
        let display = colour?.masteringDisplay.map { [UInt8]($0.prefix(16)) } ?? []
        let values = stride(from: 0, to: display.count, by: 2).map { Int(display[$0]) << 8 | Int(display[$0 + 1]) }
        try expect(values, [13250, 34500, 7500, 3000, 34000, 16000, 15635, 16450], "G, B, R, white point × 50000")
    },
    Contract("B2-47") { _ in
        let colour = VideoColour(information: hdr10)
        try expect(colour?.contentLightLevel.map { [UInt8]($0) }, [0x03, 0xE8, 0x01, 0x90], "MaxCLL 1000, MaxFALL 400")
    },
    Contract("B2-48") { _ in
        // Unverified: the run time's decimal point; the code reads a point
        let point = VideoColour(information: ["Color transfer function": "SMPTE ST2084 (PQ)", "MaxCLL": "1000.5 cd/m²"])
        try expect(point?.contentLightLevel.map { [UInt8]($0.prefix(2)) }, [0x03, 0xE9], "1000.5 rounds to 1001")
        let comma = VideoColour(information: ["Color transfer function": "SMPTE ST2084 (PQ)", "MaxCLL": "1000,5 cd/m²"])
        try expect(comma?.contentLightLevel.map { [UInt8]($0.prefix(2)) }, [0x03, 0xE8], "a comma ends the number")
    },
    Contract("B2-49") { _ in
        try expect(VideoColour(information: ["Color transfer function": ""]) == nil, "an empty value is none")
    },
]

/// What VLC 3.0.24's `EsOutUpdateInfo` writes for an HDR10 stream (es_out.c
/// formats: "%.4f cd/m²", "x=%.4f y=%.4f", "%d cd/m²"), BT.2020's primaries
/// and D65.
private let hdr10: [String: String] = [
    "Color transfer function": "SMPTE ST2084 (PQ)", "Color primaries": "ITU-R BT.2020",
    "Color space": "ITU-R BT.2020 Limited Range", "Max. luminance": "1000.0000 cd/m²", "Min. luminance": "0.0050 cd/m²",
    "Primary R": "x=0.6800 y=0.3200", "Primary G": "x=0.2650 y=0.6900", "Primary B": "x=0.1500 y=0.0600",
    "White point": "x=0.3127 y=0.3290", "MaxCLL": "1000 cd/m²", "MaxFALL": "400 cd/m²",
]

// MARK: - 6. Functions looked up with dlsym

private let symbols: [Contract] = [
    Contract("B2-50") { _ in try expect(LibVLCVideo.shared != nil, "libvlc_video_set_callbacks found") },
    Contract("B2-51") { _ in try expect(LibVLCVideo.shared != nil, "libvlc_video_set_format_callbacks found") },
    Contract("B2-52") { _ in
        try expect([LibVLCVideo.playing, LibVLCVideo.paused, LibVLCVideo.stopped, LibVLCVideo.ended, LibVLCVideo.failed],
                   [3, 4, 5, 6, 7], "libvlc_state_t")
    },
    Contract("B2-53") { _ in try expect(LibVLCVideo.stopAndWait != nil, "libvlc_media_player_stop found") },
    Contract("B2-54") { _ in try expect(LibVLCVideo.set("osd", false, on: VLCMediaPlayer()), "var_Create of a bool") },
    Contract("B2-55") { _ in try expect(LibVLCVideo.set("osd", true, on: VLCMediaPlayer()), "var_SetChecked of a bool") },
    Contract("B2-56") { _ in
        let found = try await Make.played("clip.mp4") { LibVLCVideo.resolution(of: $0).map { _ in true } }
        try expect(found == true, "input_item_GetInfo answers")
    },
    Contract("B2-57") { _ in
        let url = try Make.clip("clip.mp4")
        try expect(LibVLCVideo.inputItemURI(of: VLCMedia(url: url)), url.absoluteString, "input_item_GetURI")
    },
    Contract("B2-58") { _ in
        let handle = dlopen(nil, RTLD_NOW)
        for name in ["input_item_GetInfo", "input_item_GetURI", "libvlc_media_player_get_state", "libvlc_media_player_stop",
                     "libvlc_media_player_stop_async", "libvlc_video_set_callbacks", "libvlc_video_set_format_callbacks",
                     "var_Create", "var_SetChecked"] {
            try expect(dlsym(handle, name) != nil, "\(name) exported")
        }
        try expect(LibVLCVideo.playerState != nil, "libvlc_media_player_get_state looked up")
    },
    Contract("B2-59") { _ in
        try expect(LibVLCVideo.nativePlayer(of: VLCMediaPlayer()) != nil, "-libVLCMediaPlayer")
        try expect(LibVLCVideo.inputItemURI(of: VLCMedia(url: try Make.clip("clip.mkv"))) != nil, "-libVLCMediaDescriptor")
    },
]
