import Foundation

/// The walkthrough's eight chapters, on the sample folder
/// (`Scripts/make_sample_media.swift --walkthrough`): their names here
/// must match what the script writes. Every key a bubble names is an
/// action's (`ShortcutAction`), shown as set; a try step waits for what the
/// action does, not for a key.
enum WalkthroughChapters {
    /// The sample folder's items the chapters use.
    enum Sample {
        static let fjord = "Fjord at Sunset.jpg"
        static let lagoon = "Lagoon Sunset.jpg"
        static let blueHour = "Blue Hour.jpg"
        static let goldenValley = "Golden Valley.jpg"
        static let mkv = "Northern Lights.mkv"
        static let zip = "Desert Trip.zip"
        static let rar = "Locked.rar"
        static let rarPassword = "secret"
        static let slideshowFolder = "Lofoten"
        static let atlasFolder = "Norway"
        static let renamed = "Blue Hour at Dusk.jpg"
        static let search = "Sunset"
    }

    /// How many chapters `all` has.
    static let count = 8

    /// Every chapter, its texts in the user's language.
    @MainActor
    static func all() -> [WalkthroughChapter] {
        [basics(), videos(), slideshow(), viewing(), organizing(), archives(), atlas(), settings()]
    }

    @MainActor
    private static func basics() -> WalkthroughChapter {
        WalkthroughChapter(number: 1, title: String(localized: "Basics"),
                           summary: String(localized: "The grid, pictures large, paging, the help and the mini keyboard"),
                           setup: WalkthroughSetup(select: Sample.fjord), steps: [
            WalkthroughStep(text: String(localized: "This is the grid: the photos and videos of a folder, with its subfolders and archives as tiles. The arrow keys move the selection."),
                            keys: [WalkthroughKey(.pair(.gridPrevious, .gridNext)), WalkthroughKey(.pair(.gridRowUp, .gridRowDown))],
                            anchor: .id("grid"), place: .grid),
            WalkthroughStep(text: String(localized: "Open the selected picture large, with its key or a double click."),
                            keys: [WalkthroughKey(.action(.gridOpen))], anchor: .selectedTile, place: .grid,
                            check: .holds { $0.fullView }, showMe: { context in
                                context.selectPictureIfNone(Sample.fjord)
                                context.window.perform(.gridOpen)
                            },
                            enter: { $0.selectPictureIfNone(Sample.fjord) }),
            // On a video the keys jump through it, at the last item they stay: they were tried either way
            WalkthroughStep(text: String(localized: "Go to the next picture, or back to the one before."),
                            keys: [WalkthroughKey(.pair(.fullPrevious, .fullNext))], anchor: .id("fullImage"), place: .full,
                            check: .either(.changes(\.shownItem), .grows(\.skims)), showMe: { context in
                                // The next item, also from a video; at the last one the one before
                                let shown = context.model.shownMediaEntry?.url
                                context.model.stepMedia(+1)
                                if context.model.shownMediaEntry?.url == shown { context.model.stepMedia(-1) }
                            }),
            WalkthroughStep(text: String(localized: "Back to the grid."),
                            keys: [WalkthroughKey(.action(.closeFullView))], place: .window,
                            check: .holds { !$0.fullView }, showMe: { $0.window.perform(.closeFullView) }),
            WalkthroughStep(text: String(localized: "The help lists every key, with a search on top. Open it."),
                            keys: [WalkthroughKey(.action(.help))], place: .window,
                            check: .holds { $0.help }, showMe: { $0.window.perform(.help) }),
            WalkthroughStep(text: String(localized: "Close the help with esc. The mini keyboard shows the keys that work right now: switch it on."),
                            keys: [WalkthroughKey(.action(.miniKeyboard))], anchor: .ids(["miniKeyboard", "keyboardButton"]), place: .window,
                            check: .holds { $0.miniKeyboard }, showMe: { context in
                                context.model.showHelp = false
                                context.model.showMiniKeyboard = true
                            }),
        ])
    }

    @MainActor
    private static func videos() -> WalkthroughChapter {
        WalkthroughChapter(number: 2, title: String(localized: "Videos"),
                           summary: String(localized: "An MKV video, jumping through it, the volume"),
                           setup: WalkthroughSetup(select: Sample.mkv), steps: [
            WalkthroughStep(text: String(localized: "“Northern Lights” is an MKV video. Schnellbild plays MKV, WebM, AVI and many more by itself. Open it."),
                            keys: [WalkthroughKey(.action(.gridOpen))], anchor: .selectedTile, place: .grid, item: Sample.mkv,
                            check: .holds { $0.fullView && $0.showsVideo }, showMe: { context in
                                context.select(Sample.mkv)
                                context.window.perform(.gridOpen)
                            }),
            WalkthroughStep(text: String(localized: "Move the mouse over the video for its control bar: play, position, volume, speed and subtitles."),
                            keys: [WalkthroughKey(.action(.fullSpace), label: String(localized: "Play / pause"))],
                            anchor: .id("videoBar"), place: .video, enter: { $0.model.holdVideoBar = true }),
            WalkthroughStep(text: String(localized: "Jump through the video, a tenth of its length at a time."),
                            keys: [WalkthroughKey(.pair(.fullPrevious, .fullNext))], place: .video,
                            check: .either(.grows(\.videoSeeks), .either(.grows(\.skims), .changes(\.shownItem))), showMe: { $0.window.perform(.fullNext) }),
            WalkthroughStep(text: String(localized: "Turn the volume down or up."),
                            keys: [WalkthroughKey(.pair(.fullUp, .fullDown), label: String(localized: "Volume up / down"))], place: .video,
                            check: .either(.changes(\.volumeChange), .changes(\.volume)), showMe: { $0.window.perform(.fullDown) }),
            WalkthroughStep(text: String(localized: "Subtitles and the speed have keys of their own, in the slideshow too."),
                            keys: [WalkthroughKey(.action(.subtitles)), WalkthroughKey(.pair(.slower, .faster))]),
        ])
    }

    @MainActor
    private static func slideshow() -> WalkthroughChapter {
        WalkthroughChapter(number: 3, title: String(localized: "Slideshow"),
                           summary: String(localized: "The slideshow through every subfolder, and its playlist"),
                           setup: WalkthroughSetup(select: Sample.fjord), steps: [
            WalkthroughStep(text: String(localized: "The slideshow plays every photo and video of the folder in full screen, those in its subfolders too. Start it."),
                            keys: [WalkthroughKey(.action(.startSlideshow))], anchor: .id("slideshowButton"), place: .grid,
                            check: .holds { $0.slideshow }, showMe: { $0.window.perform(.startSlideshow) }),
            WalkthroughStep(text: String(localized: "Open the playlist: the show's order, with the items from the subfolders."),
                            keys: [WalkthroughKey(.action(.playlist))], place: .slideshow,
                            check: .holds { $0.playlist }, showMe: { $0.window.perform(.playlist) }),
            WalkthroughStep(text: String(localized: "Drag items in the playlist to change the order; a click shows one."),
                            keys: [WalkthroughKey(.action(.showPause))], anchor: .id("playlist"), place: .slideshow,
                            enter: { if !$0.model.showPlaylist { $0.model.togglePlaylist() } }),
            WalkthroughStep(text: String(localized: "End the slideshow. The first press closes the playlist."),
                            keys: [WalkthroughKey(.action(.endSlideshow))],
                            check: .holds { !$0.slideshow }, showMe: { $0.model.endSlideshow() }),
        ])
    }

    @MainActor
    private static func viewing() -> WalkthroughChapter {
        WalkthroughChapter(number: 4, title: String(localized: "Viewing"),
                           summary: String(localized: "Zoom, rotate, auto enhance, the sliders, the histogram"),
                           setup: WalkthroughSetup(select: Sample.lagoon, open: true), steps: [
            WalkthroughStep(text: String(localized: "Zoom in and out. 0 fits the picture to the window, 1 shows it at 100 %."),
                            keys: [WalkthroughKey(.pair(.zoomIn, .zoomOut)), WalkthroughKey(.pair(.zoomFit, .zoomActual))],
                            anchor: .id("fullImage"), place: .full,
                            check: .changes(\.zoom), showMe: { $0.window.perform(.zoomIn) }),
            WalkthroughStep(text: String(localized: "Turn the picture. Like everything here, it changes the view, never the file."),
                            keys: [WalkthroughKey(.pair(.rotateLeft, .rotateRight))], place: .full,
                            check: .changes(\.rotation), showMe: { $0.window.perform(.rotateRight) }),
            WalkthroughStep(text: String(localized: "Auto enhance sets exposure, contrast, saturation and sharpness for each picture."),
                            keys: [WalkthroughKey(.action(.enhance))], anchor: .id("enhanceButton"), place: .full,
                            check: .holds { $0.enhance }, showMe: { $0.window.perform(.enhance) }),
            WalkthroughStep(text: String(localized: "The sliders adjust the picture by hand."),
                            keys: [WalkthroughKey(.action(.adjust))], anchor: .id("adjustButton"), place: .full,
                            check: .holds { $0.adjustments }, showMe: { $0.window.perform(.adjust) }),
            // Time to try them: they stay open until Continue
            WalkthroughStep(text: String(localized: "Drag a slider: the picture changes at once. “Reset to original” takes it all back."),
                            anchor: .id("adjustButton"), place: .full, enter: { $0.model.showAdjustments = true }),
            // The panel shows only once H is pressed: until then the picture it measures
            WalkthroughStep(text: String(localized: "The histogram shows clipped highlights in red and crushed shadows in blue."),
                            keys: [WalkthroughKey(.action(.histogram))], anchor: .ids(["histogram", "fullImage"]), place: .full,
                            check: .holds { $0.histogram }, showMe: { $0.window.perform(.histogram) },
                            // The sliders would cover the picture and the panel
                            enter: { $0.model.showAdjustments = false }),
        ])
    }

    @MainActor
    private static func organizing() -> WalkthroughChapter {
        WalkthroughChapter(number: 5, title: String(localized: "Organizing"),
                           summary: String(localized: "Rename, a new folder, the Trash and Undo, the dual pane"),
                           setup: WalkthroughSetup(select: Sample.blueHour, changesSamples: true), steps: [
            WalkthroughStep(text: String(localized: "Rename the selected picture: type a new name and confirm with ↩."),
                            keys: [WalkthroughKey(.action(.gridRename))], anchor: .selectedTile, place: .grid,
                            check: .grows(\.fileActions), showMe: { context in
                                let model = context.model
                                // A picture: a video or archive can't take a picture's name
                                if model.selectedEntry?.kind != .image { context.selectPicture(Sample.blueHour) }
                                guard let entry = model.selectedEntry, entry.kind == .image else { return }
                                model.renameTarget = nil
                                Task {
                                    do { try await model.rename(entry, to: Sample.renamed) }
                                    // (taken: done before, and gone back to the step)
                                    catch { _ = try? await model.rename(entry, to: "2 " + Sample.renamed) }
                                }
                            },
                            enter: { $0.selectPictureIfNone(Sample.blueHour) }),
            WalkthroughStep(text: String(localized: "Make a new folder and give it a name."),
                            keys: [WalkthroughKey(.action(.newFolder))], place: .grid,
                            check: .grows(\.fileActions), showMe: { context in
                                let model = context.model
                                model.newFolderRequested = false
                                let name = String(localized: "New Folder")
                                Task {
                                    do { try await model.createFolder(named: name) }
                                    catch { _ = try? await model.createFolder(named: name + " 2") }
                                }
                            }),
            WalkthroughStep(text: String(localized: "Move the selected picture to the Trash. Schnellbild asks first."),
                            keys: [WalkthroughKey(.action(.trash))], anchor: .selectedTile, place: .grid,
                            check: .grows(\.fileActions), showMe: { context in
                                context.selectPictureIfNone(Sample.goldenValley)
                                context.model.moveSelectionToTrash()
                            },
                            enter: { $0.selectPicture(Sample.goldenValley) }),
            WalkthroughStep(text: String(localized: "Changed your mind? Undo brings it back. It also takes back a rename, a move, a copy or a new folder."),
                            keys: [WalkthroughKey(.fixed([KeyChord(.char("z"), command: true)]), label: String(localized: "Undo"))], place: .window,
                            check: WalkthroughCheck.grows(\.undone).orAlready { !$0.canUndo }, showMe: { context in
                                // Never one of the user's own actions from before
                                guard context.model.undoHistory.nextUndoStays(inside: context.root) else { return }
                                context.model.undo()
                            }),
            WalkthroughStep(text: String(localized: "The dual pane shows two folders side by side."),
                            keys: [WalkthroughKey(.action(.toggleDual))], anchor: .id("dualPaneButton"), place: .grid,
                            check: .holds { $0.dual }, showMe: { $0.window.perform(.toggleDual) }),
            WalkthroughStep(text: String(localized: "Copy the selected picture into the other pane's folder. Moving and switching panes have keys too."),
                            keys: [WalkthroughKey(.action(.copyToOther)), WalkthroughKey(.action(.moveToOther)),
                                   WalkthroughKey(.action(.switchPane))], place: .panes,
                            check: .grows(\.fileActions), showMe: { context in
                                context.selectPictureIfNone(Sample.goldenValley)
                                _ = context.window.sendToOtherPane(how: .copy)
                            },
                            enter: { context in
                                // The other pane in the sample folder too, the picture selected on the left
                                if !context.window.dual { context.window.setDual(true) }
                                guard let right = context.window.right else { return }
                                right.open(folder: context.root.appendingPathComponent(Sample.slideshowFolder, isDirectory: true))
                                context.window.activate(context.window.left)
                                context.selectPicture(Sample.goldenValley)
                            }),
        ])
    }

    @MainActor
    private static func archives() -> WalkthroughChapter {
        WalkthroughChapter(number: 6, title: String(localized: "Archives"),
                           summary: String(localized: "A ZIP opened like a folder, a RAR with a password"),
                           setup: WalkthroughSetup(select: Sample.zip), steps: [
            WalkthroughStep(text: String(localized: "A ZIP archive opens like a folder. Nothing is unpacked to the disk."),
                            keys: [WalkthroughKey(.action(.gridOpen))], anchor: .selectedTile, place: .grid, item: Sample.zip,
                            check: .holds { $0.inArchive }, showMe: { context in
                                context.select(Sample.zip)
                                context.window.perform(.gridOpen)
                            }),
            WalkthroughStep(text: String(localized: "Inside an archive the grid, the full view and the slideshow work as in a folder. Go back out."),
                            keys: [WalkthroughKey(.action(.gridBack))], place: .window,
                            check: .holds { !$0.inArchive }, showMe: { $0.window.perform(.gridBack) }),
            WalkthroughStep(text: String(localized: "“Locked.rar” needs a password. Open it and type “secret”."),
                            keys: [WalkthroughKey(.action(.gridOpen))], anchor: .selectedTile, place: .grid, item: Sample.rar,
                            check: .holds { $0.inArchive && $0.folder?.contains("/" + Sample.rar) == true }, showMe: { context in
                                let model = context.model
                                if model.passwordRequest != nil { model.submitPassword(Sample.rarPassword); return }
                                context.select(Sample.rar)
                                context.window.perform(.gridOpen)
                                // The password sheet comes once the archive was looked into
                                Task { @MainActor in
                                    for _ in 0..<50 {
                                        if model.passwordRequest != nil { model.submitPassword(Sample.rarPassword); return }
                                        if model.folderURL.flatMap(ArchivePath.split) != nil { return }
                                        try? await Task.sleep(for: .milliseconds(100))
                                    }
                                }
                            },
                            enter: { $0.select(Sample.rar) }),
            WalkthroughStep(text: String(localized: "A password that opens an archive is kept in your keychain and tried on other protected archives. Settings forgets them."),
                            keys: [WalkthroughKey(.action(.gridBack))]),
        ])
    }

    @MainActor
    private static func atlas() -> WalkthroughChapter {
        WalkthroughChapter(number: 7, title: String(localized: "Atlas"),
                           summary: String(localized: "The map, the globe, the timeline and the Atlas's tour"),
                           setup: WalkthroughSetup(folder: Sample.atlasFolder), steps: [
            WalkthroughStep(text: String(localized: "Photos with a place show on a map. The view key goes from the grid to the list, then to the Atlas."),
                            keys: [WalkthroughKey(.action(.toggleList))], anchor: .id("viewModePicker"), place: .grid,
                            check: .holds { $0.atlas }, showMe: { $0.model.viewMode = .atlas }),
            WalkthroughStep(text: String(localized: "Each photo sits where it was taken. Zoom out far and the map turns into a globe."),
                            keys: [WalkthroughKey(.pair(.largerThumbnails, .smallerThumbnails), label: String(localized: "Zoom the map in / out"))],
                            anchor: .id("atlas"), place: .atlas),
            WalkthroughStep(text: String(localized: "The timeline under the map: drag across it and the map shows only those days."),
                            anchor: .id("timeline"), place: .atlas),
            WalkthroughStep(text: String(localized: "The Atlas's tour flies from place to place in the order of time, in full screen. Start it."),
                            keys: [WalkthroughKey(.action(.startTour))], anchor: .id("tourButton"), place: .atlas,
                            check: .holds { $0.touring }, showMe: { $0.window.perform(.startTour) },
                            // Days without photos picked on the timeline would leave the tour nothing
                            enter: { $0.model.atlas.range = nil }),
            WalkthroughStep(text: String(localized: "Pause it, go to the previous or next place, then end the tour."),
                            keys: [WalkthroughKey(.action(.tourPause)), WalkthroughKey(.pair(.tourPrevious, .tourNext)),
                                   WalkthroughKey(.action(.endTour))],
                            check: .holds { !$0.touring }, showMe: { $0.model.atlas.endTour() }),
        ])
    }

    @MainActor
    private static func settings() -> WalkthroughChapter {
        WalkthroughChapter(number: 8, title: String(localized: "Your settings"),
                           summary: String(localized: "Light or dark, your own keys, search and sort"),
                           setup: WalkthroughSetup(select: Sample.fjord), steps: [
            WalkthroughStep(text: String(localized: "Settings has light or dark, hidden files, the slideshow's time per picture and the folder previews."),
                            keys: [WalkthroughKey(.fixed([KeyChord(.char(","), command: true)]), label: String(localized: "Settings"))]),
            WalkthroughStep(text: String(localized: "Under Settings → Keyboard every action can get keys of your own, or Phiewer's. The bubbles here show the keys as you set them.")),
            WalkthroughStep(text: String(localized: "The search finds folders, pictures and videos by name, in every subfolder. Type a part of a name, such as “Sunset”."),
                            keys: [WalkthroughKey(.action(.search))], anchor: .id("searchField"), place: .search, steady: 5,
                            check: .holds { $0.searching }, showMe: { $0.model.searchText = Sample.search }),
            WalkthroughStep(text: String(localized: "Sort by name, kind, date or size, with the menu or the keys. The same key again reverses the order."),
                            keys: [WalkthroughKey(.range(ShortcutAction.sorts), label: String(localized: "Sort"))], anchor: .id("sortMenu"), place: .search,
                            check: .changes(\.sort), showMe: { $0.window.perform(.sortTaken) }),
            WalkthroughStep(text: String(localized: "That's all. The walkthrough stays in the Help menu, and the help lists every key."),
                            keys: [WalkthroughKey(.action(.help))]),
        ])
    }
}
