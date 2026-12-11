import XCTest
import VLCKit
import VLCFrames
@testable import Schnellbild

/// The rows of docs/mapping/B1-keyboard.md, each checked through the app's own
/// code for every variant it names (see Contract). The variants
/// `schnellbild` and `phiewer` are the two presets of Settings → Keyboard.
enum B1Contracts {
    static let rows: [Contract] = keyCodes + phiewer + iina

    /// A row whose check runs on the main actor, where the key handling lives.
    static func row(_ id: String, variants: [String] = ["all"],
                    _ check: @escaping @MainActor @Sendable (_ variant: String) throws -> Void) -> Contract {
        Contract(id, variants: variants) { variant in try await MainActor.run { try check(variant) } }
    }

    // MARK: Hardware key codes (Events.h)

    /// Events.h's virtual key codes and the key the app reads for each.
    static let codes: [(id: String, code: UInt16, key: BrowserModel.KeyInput)] = [
        ("B1-01", 0x33, .backspace), ("B1-02", 0x35, .escape), ("B1-03", 0x24, .enter), ("B1-04", 0x4C, .enter),
        ("B1-05", 0x31, .space), ("B1-06", 0x7B, .left), ("B1-07", 0x7C, .right), ("B1-08", 0x7D, .down),
        ("B1-09", 0x7E, .up), ("B1-10", 0x73, .home), ("B1-11", 0x77, .end), ("B1-12", 0x7A, .f1),
        ("B1-13", 0x78, .f2), ("B1-14", 0x63, .f3), ("B1-15", 0x76, .f4), ("B1-16", 0x60, .f5),
        ("B1-17", 0x61, .f6), ("B1-18", 0x62, .f7), ("B1-19", 0x64, .f8), ("B1-20", 0x65, .f9),
        ("B1-21", 0x6D, .f10), ("B1-22", 0x72, .insert), ("B1-23", 0x30, .tab),
    ]

    static let keyCodes: [Contract] = codes.map { entry in
        row(entry.id) { _ in
            try expect(ContentView.keyInput(code: entry.code, characters: ""), entry.key, "key code \(entry.code)")
        }
    } + [
        row("B1-24") { _ in
            // kVK_PageUp 0x74, kVK_PageDown 0x79: no action of the app's, nor a selection key
            for code: UInt16 in [0x74, 0x79] {
                try expect(ContentView.keyInput(code: code, characters: "\u{F72C}") == nil, "key code \(code) reads as no key")
                try expect(!ContentView.movesSelection(code: code), "key code \(code) moves no selection")
            }
        },
        row("B1-25") { _ in
            // kVK_ForwardDelete 0x75
            try expect(ContentView.keyInput(code: 0x75, characters: "\u{F728}") == nil, "⌦ reads as no key")
            try expect(!ContentView.movesSelection(code: 0x75), "⌦ moves no selection")
        },
        row("B1-26") { _ in
            // kVK_ANSI_A 0x00, kVK_ANSI_S 0x01, kVK_ANSI_C 0x08, kVK_ANSI_M 0x2E: the character typed
            for (code, typed) in [(UInt16(0x00), "a"), (0x01, "s"), (0x08, "C"), (0x2E, "m")] {
                try expect(ContentView.keyInput(code: code, characters: typed), .char(Character(typed)), "key code \(code)")
            }
        },
        row("B1-27") { _ in
            // CLAUDE.md's list: the same 23 codes as Events.h, each read as its key
            let documented: [UInt16] = [51, 53, 36, 76, 49, 123, 124, 125, 126, 115, 119, 122, 120, 99, 118, 96, 97, 98,
                                        100, 101, 109, 114, 48]
            try expect(documented, codes.map(\.code), "the documented codes")
            for row in codes { try expect(ContentView.keyInput(code: row.code, characters: ""), row.key, "key code \(row.code)") }
            // Home, End and the arrows move the selection; nothing else
            try expect(documented.filter { ContentView.movesSelection(code: $0) }, [123, 124, 125, 126, 115, 119], "the selection keys")
        },
    ]

    // MARK: The preset "As in Phiewer"

    static let presets = ["schnellbild", "phiewer"]

    /// The action's keys in the variant's preset, in the stored form.
    @MainActor static func keys(_ action: ShortcutAction, _ variant: String) -> [String] {
        action.keys(in: variant == "phiewer" ? .phiewer : .schnellbild).map(\.stored)
    }

    /// Checks the action's keys: `schnellbild` in Schnellbild's preset, `phiewer` in Phiewer's.
    @MainActor static func keys(_ action: ShortcutAction, _ variant: String, schnellbild: [String], phiewer: [String]) throws {
        try expect(keys(action, variant), variant == "phiewer" ? phiewer : schnellbild, "\(action) in \(variant)")
    }

    /// What a typed key does in the variant's preset where `scope` is.
    @MainActor static func resolve(_ stored: String, in scope: ShortcutScope, _ variant: String) -> Shortcuts.Resolution {
        let shortcuts = Shortcuts(defaults: makeTestDefaults())
        shortcuts.choose(variant == "phiewer" ? .phiewer : .schnellbild)
        return shortcuts.resolve(KeyChord(stored: stored)!, in: scope)
    }

    static let phiewer: [Contract] = [
        row("B1-28", variants: presets) { v in
            try keys(.fullNextItem, v, schnellbild: ["@right"], phiewer: ["right"])
            try keys(.fullPreviousItem, v, schnellbild: ["@left"], phiewer: ["left"])
        },
        row("B1-29", variants: presets) { v in
            try keys(.gridNext, v, schnellbild: ["right"], phiewer: ["right"])
            try keys(.gridPrevious, v, schnellbild: ["left"], phiewer: ["left"])
        },
        row("B1-30", variants: presets) { v in
            try keys(.gridRowUp, v, schnellbild: ["up"], phiewer: ["up"])
            try keys(.gridRowDown, v, schnellbild: ["down"], phiewer: ["down"])
        },
        row("B1-31", variants: presets) { v in
            try keys(.fullNext, v, schnellbild: ["right"], phiewer: ["@right"])
            try keys(.fullPrevious, v, schnellbild: ["left"], phiewer: ["@left"])
        },
        row("B1-32", variants: presets) { v in
            try keys(.fullSpace, v, schnellbild: ["space"], phiewer: ["space"])
            try keys(.showPause, v, schnellbild: ["space"], phiewer: ["space"])
        },
        row("B1-33", variants: presets) { v in
            try keys(.gridOpen, v, schnellbild: ["space", "f3"], phiewer: ["space", "f3"])
        },
        row("B1-34", variants: presets) { v in
            try keys(.zoomIn, v, schnellbild: ["+", "@+"], phiewer: ["+", "@+"])
            try keys(.zoomOut, v, schnellbild: ["-", "@-"], phiewer: ["-", "@-"])
            try keys(.largerThumbnails, v, schnellbild: ["+", "@+"], phiewer: ["+", "@+"])
            try keys(.smallerThumbnails, v, schnellbild: ["-", "@-"], phiewer: ["-", "@-"])
        },
        row("B1-35", variants: presets) { v in
            try keys(.trash, v, schnellbild: ["@delete", "f8"], phiewer: ["delete", "@delete", "f8"])
            let resolved = resolve("delete", in: .grid, v)
            try expect(resolved, v == "phiewer" ? .custom(.trash) : .standard, "⌫ in the grid")
        },
        row("B1-36", variants: presets) { v in
            try keys(.gridBack, v, schnellbild: ["delete"], phiewer: [])
        },
        row("B1-37", variants: presets) { v in
            try keys(.closeFullView, v, schnellbild: ["escape", "delete", "return"], phiewer: ["escape", "return"])
        },
        row("B1-38", variants: presets) { v in
            try keys(.endSlideshow, v, schnellbild: ["escape", "s", "return", "delete"],
                     phiewer: ["~@s", "escape", "s", "return"])
            let resolved = resolve("delete", in: .show, v)
            try expect(resolved, v == "phiewer" ? .custom(.trash) : .standard,
                       v == "phiewer" ? "⌫ in the slideshow is Delete" : "⌫ in the slideshow ends it")
            try expect(resolve("@delete", in: .show, v), .standard, "⌘⌫ in the slideshow is Move to Trash")
        },
        row("B1-39", variants: presets) { v in
            try keys(.gridRename, v, schnellbild: ["return", "f2", "$f6"], phiewer: ["@r", "return", "f2", "$f6"])
        },
        row("B1-40", variants: presets) { v in
            try keys(.fullRename, v, schnellbild: ["f2"], phiewer: ["@r", "f2"])
        },
        row("B1-41", variants: presets) { v in
            try keys(.reload, v, schnellbild: ["@r"], phiewer: [])
        },
        row("B1-42", variants: presets) { v in
            try keys(.toggleList, v, schnellbild: ["l"], phiewer: ["~@l", "l"])
        },
        row("B1-43", variants: presets) { v in
            try keys(.startSlideshow, v, schnellbild: ["s"], phiewer: ["~@s", "s"])
        },
        row("B1-44", variants: presets) { v in
            try keys(.endSlideshow, v, schnellbild: ["escape", "s", "return", "delete"],
                     phiewer: ["~@s", "escape", "s", "return"])
        },
        row("B1-45", variants: presets) { v in
            try keys(.newFolder, v, schnellbild: ["$@n", "f7"], phiewer: ["$@n", "f7"])
        },
        row("B1-46", variants: presets) { v in
            try keys(.markAll, v, schnellbild: ["@a"], phiewer: ["@a"])
        },
        row("B1-47", variants: presets) { v in
            try keys(.search, v, schnellbild: ["@f"], phiewer: ["@f"])
        },
        row("B1-48", variants: presets) { v in
            try keys(.openFolder, v, schnellbild: ["@o"], phiewer: ["@o"])
        },
        row("B1-49", variants: presets) { v in
            try keys(.reveal, v, schnellbild: ["$@r"], phiewer: ["$@r"])
        },
        row("B1-50", variants: presets) { v in
            try keys(.info, v, schnellbild: ["i", "@i"], phiewer: ["^@2", "i", "@i"])
            let resolved = resolve("^@2", in: .full, v)
            try expect(resolved, v == "phiewer" ? .custom(.info) : .free, "⌃⌘2 in the full view")
        },
        row("B1-51", variants: presets) { _ in
            for stored in ["@z", "$@z", "@c", "@v"] {
                try expect(Shortcuts.isReserved(KeyChord(stored: stored)!), "\(stored) is the system's")
            }
        },
        row("B1-52", variants: presets) { v in
            try keys(.bookmark, v, schnellbild: ["@d"], phiewer: ["@d"])
        },
        row("B1-53", variants: presets) { v in
            for (number, action) in ShortcutAction.sorts.enumerated() {
                try keys(action, v, schnellbild: ["@\(number + 1)"], phiewer: ["@\(number + 1)"])
            }
        },
        row("B1-54", variants: presets) { v in
            // Phiewer's keys for features Schnellbild doesn't have belong to no action
            for stored in ["@l", "$@p", "~@x", "^@t", "@0", "@p", "$@s", "^@1", "^@3"] {
                let holders = ShortcutAction.allCases.filter { keys($0, v).contains(stored) }
                try expect(holders.isEmpty, "\(stored) belongs to \(holders) in \(v)")
            }
        },
        row("B1-55", variants: presets) { v in
            for action: ShortcutAction in [.tourPrevious, .tourNext, .listUp, .listDown, .listShow, .listTakeOut,
                                           .fullFineBack, .fullFineAhead] {
                try expect(keys(action, v), keys(action, "schnellbild"), "\(action) in \(v)")
            }
        },
    ]

    // MARK: Keys as IINA (iina-default-input.conf, mpv)

    static let iina: [Contract] = [
        row("B1-56", variants: presets) { v in
            try keys(.subtitles, v, schnellbild: ["v"], phiewer: ["v"])
        },
        row("B1-57", variants: presets) { v in
            try expect(Shortcuts.shiftIgnored(.char("v")), "⇧ with a letter is the letter")
            let (shifted, plain) = (resolve("$v", in: .full, v), resolve("v", in: .full, v))
            try expect(shifted, plain, "⇧V as V")
        },
        row("B1-58", variants: presets) { v in
            try keys(.nextSubtitle, v, schnellbild: ["^@s"], phiewer: ["^@s"])
        },
        row("B1-59", variants: presets) { v in
            try keys(.nextSubtitle, v, schnellbild: ["^@s"], phiewer: ["^@s"])
            // mpv's track_next: each track, after the last none, after none the first
            let tracks = [MediaTrack(id: 3, name: "A", language: "en"), MediaTrack(id: 4, name: "B", language: "de")]
            try expect(VideoTracks.nextSubtitle(after: 3, in: tracks), 4, "after the first")
            try expect(VideoTracks.nextSubtitle(after: 4, in: tracks), nil, "after the last")
            try expect(VideoTracks.nextSubtitle(after: nil, in: tracks), 3, "after none")
        },
        row("B1-60", variants: presets) { v in
            try keys(.nextAudio, v, schnellbild: ["^@a"], phiewer: ["^@a"])
            // mpv's track_next for audio too: after the last none; one track: off, on
            let tracks = [MediaTrack(id: 1, name: "A", language: "en"), MediaTrack(id: 2, name: "B", language: "de")]
            try expect(VideoTracks.nextAudio(after: 1, in: tracks), 2, "after the first")
            try expect(VideoTracks.nextAudio(after: 2, in: tracks), nil, "after the last")
            try expect(VideoTracks.nextAudio(after: nil, in: tracks), 1, "after none")
            try expect(VideoTracks.nextAudio(after: 1, in: Array(tracks.prefix(1))), nil, "one track on")
            try expect(VideoTracks.nextAudio(after: nil, in: Array(tracks.prefix(1))), 1, "one track off")
            try expect(VideoTracks.nextAudio(after: nil, in: []), nil, "no track")
        },
        row("B1-61", variants: presets) { v in
            try keys(.normalSpeed, v, schnellbild: ["@\\"], phiewer: ["@\\"])
        },
        row("B1-62", variants: presets) { v in
            // IINA's ⌘[ ⌘] (speed) are Back / Forward here
            try keys(.back, v, schnellbild: ["@["], phiewer: ["@["])
            try keys(.forward, v, schnellbild: ["@]"], phiewer: ["@]"])
        },
        row("B1-63", variants: presets) { v in
            try keys(.slower, v, schnellbild: ["<"], phiewer: ["<"])
            try keys(.faster, v, schnellbild: [">"], phiewer: [">"])
        },
    ]
}

final class B1KeyboardContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B1Contracts.rows)
    }

    /// B1-60 through VLC: `VideoTracks.noAudio` is VLCKit's "Pass -1 to
    /// disable", so ⌃⌘A's "no sound track" reaches VLC as it is.
    @MainActor
    func testVLCPlaysNoSoundTrackForNoAudio() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("UITests/Fixtures/tracks.mkv")
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: false, onStateChange: { _, _ in })
        defer { control.stop() }
        control.attach(to: NSView())
        await waitUntil({ control.tracks.audio.count == 2 && control.tracks.audioID != nil }, timeout: 15)
        let first: Int = try XCTUnwrap(control.tracks.audio.first?.id)
        control.selectAudioTrack(VideoTracks.noAudio)
        await waitUntil({ control.player.currentAudioTrackIndex == -1 }, timeout: 5)
        XCTAssertNil(control.tracks.audioID, "no sound track")
        control.selectAudioTrack(first)
        await waitUntil({ Int(control.player.currentAudioTrackIndex) == first }, timeout: 5)
        XCTAssertEqual(control.tracks.audioID, first)
    }
}
