import SwiftUI
import UniformTypeIdentifiers
import VLCFrames

/// The grid. Lazy so only visible tiles are loaded. ".." and
/// folders first, then images/videos.
struct ThumbnailGridView: View {
    @EnvironmentObject var model: BrowserModel
    @Environment(\.colorSchemeContrast) private var contrast

    private let spacing: CGFloat = 12
    private let padding: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let side = model.thumbnailSide
            let available = geo.size.width - padding * 2
            let count = max(1, Int((available + spacing) / (side + spacing)))
            let columns = Array(repeating: GridItem(.fixed(side), spacing: spacing), count: count)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: spacing) {
                        // Identity is the file URL only: an index-based id makes the lazy
                        // grid keep showing stale cells when the list changes in place
                        // (search, sort, rename).
                        let filtering = model.isFiltering
                        let cursorID = model.selectedEntry?.id
                        ForEach(model.entries) { entry in
                            cell(entry: entry, cursor: entry.id == cursorID, side: side, filtering: filtering)
                        }
                    }
                    .padding(padding)
                    // The files the grid doesn't show, by name: a folder with
                    // only these isn't empty
                    if !model.isFiltering, !model.otherFiles.isEmpty {
                        OtherFilesList(files: model.otherFiles)
                            .padding(.horizontal, padding)
                            .padding(.bottom, padding)
                    }
                }
                // Undo / Redo also where there is no tile (a tile's own menu has them on top)
                .contentShape(Rectangle())
                .contextMenu { UndoMenuItems(history: model.undoHistory, model: model) }
                .modifier(ClickableArea(pane: ObjectIdentifier(model), view: "grid"))
                // For the UI tests only (VoiceOver would read it): the columns the keys
                // step by, and as laid out
                .accessibilityIdentifier("grid")
                .accessibilityValue(test: "\(model.columnCount) columns, \(count) laid out, selection \(model.selection.map(String.init) ?? "none")")
                // Also when the grid first appears (a folder loaded, Back from a
                // subfolder): the selection may be far down, so show it at once.
                .onChange(of: model.selection, initial: true) { oldValue, newValue in
                    guard let newValue, model.entries.indices.contains(newValue) else { return }
                    if model.clickedSelection == newValue { model.clickedSelection = nil; return }
                    let id = model.entries[newValue].id
                    if oldValue == newValue {
                        proxy.scrollTo(id, anchor: .center)
                    } else {
                        withAnimation(Motion.animation(.easeOut(duration: 0.15))) {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }
            }
            .onChange(of: count, initial: true) { _, newCount in
                model.columnCount = newCount
            }
        }
    }

    private func cell(entry: GridEntry, cursor: Bool, side: CGFloat, filtering: Bool) -> some View {
        // The cursor has the ring; marked items (⌘ / ⇧ / Insert) a tint and a checkmark
        let marked = model.isMarked(entry)
        let location = filtering ? model.relativeLocation(of: entry) : nil
        return VStack(spacing: 2) {
            tile(for: entry, side: side, cursor: cursor, marked: marked)
                .modifier(EntryAccessibility(entry: entry, selected: cursor || marked, location: location))
                .accessibilityIdentifier("tile.\(entry.name)")
            // VoiceOver reads the tile (name and kind); the UI tests find the names
            Text(entry.name)
                .font(.caption2)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: side)
                .foregroundStyle(cursor || marked ? .primary : .secondary)
                .opacity(model.isEmptyFolder(entry) ? (contrast == .increased ? 0.8 : 0.5) : 1)
                .accessibilityHidden(!TestSwitches.on)
            if let location {
                // Search results from subfolders: where they live.
                Text(location)
                    .font(.caption2)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(width: side)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(!TestSwitches.on)
            }
        }
        .contentShape(Rectangle())
        .modifier(EntryInteractions(entry: entry))
        // Where a result lives; sorting by distance, how far away it was taken
        .toolTip([location.map { "\($0)/\(entry.name)" }, model.knownDistance(of: entry.url).map(GeoPoint.describeDistance)]
            .compactMap { $0 }.joined(separator: "\n"))
    }

    @ViewBuilder
    func tile(for entry: GridEntry, side: CGFloat, cursor: Bool, marked: Bool) -> some View {
        switch entry.kind {
        case .parent:
            FolderTile(folder: nil, side: side, isSelected: cursor, isMarked: marked, icon: .enclosingFolder)
        case .folder:
            let archive = entry.isArchive
            if let drive = FolderTile.driveImage(entry.url) {
                FolderTile(folder: entry.url, side: side, isSelected: cursor, isMarked: marked, icon: .symbol(drive),
                           kindLabel: "drive", previews: false)
            } else {
                FolderTile(folder: entry.browseURL, side: side, isSelected: cursor, isMarked: marked,
                           icon: archive ? .archive(entry.url) : .folder,
                           isEmpty: model.isEmptyFolder(entry), kindLabel: archive ? "archive" : "folder",
                           unfinished: entry.unfinishedNote)
            }
        case .image, .video:
            ThumbnailView(url: entry.url, side: side, isSelected: cursor, isMarked: marked, isVideo: entry.kind == .video,
                          modified: entry.previewDate, unfinished: entry.unfinishedNote)
        }
    }
}

/// A tile or a list row as one element for VoiceOver: "name, kind" (and
/// where a search found it), selected or marked as the trait, Open as an
/// action.
struct EntryAccessibility: ViewModifier {
    let entry: GridEntry
    let selected: Bool
    var location: String? = nil
    @EnvironmentObject var model: BrowserModel

    /// "a.jpg, Picture", "album, Folder without pictures or videos".
    static func label(_ entry: GridEntry, emptyFolder: Bool, location: String?) -> String {
        let kind: String
        switch entry.kind {
        case .parent: return String(localized: "Enclosing Folder")
        case .folder:
            if FolderTile.driveImage(entry.url) != nil {
                kind = String(localized: "Drive")
            } else if entry.isArchive {
                kind = emptyFolder ? String(localized: "Archive without pictures or videos") : String(localized: "Archive")
            } else {
                kind = emptyFolder ? String(localized: "Folder without pictures or videos") : String(localized: "Folder")
            }
        case .image: kind = String(localized: "Picture")
        case .video: kind = String(localized: "Video")
        }
        return [entry.name, kind, entry.unfinishedNote,
                location.map { String(localized: "in \($0)") }].compactMap { $0 }.joined(separator: ", ")
    }

    func body(content: Content) -> some View {
        content
            .accessibilityLabel(Self.label(entry, emptyFolder: model.isEmptyFolder(entry), location: location))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityAction { model.click(entry, command: false, shift: false) }
            .accessibilityAction(named: Text("Open")) {
                model.searchFocused = false
                guard model.select(entry) else { return }
                model.activateSelection()
            }
    }
}

/// What a folder tile draws under its previews: the icons the Finder shows
/// (macOS's folder, the icon of an archive's type), so a folder looks the
/// same in Schnellbild as on the desktop, else a symbol (drives).
enum FolderIcon: Equatable {
    case folder
    /// `..`: macOS's folder with an arrow up pressed into it, as macOS draws
    /// its own folders with a purpose (Downloads: an arrow down).
    case enclosingFolder
    /// An archive, by its file's type.
    case archive(URL)
    case symbol(String)

    /// macOS's own icon: the folder, or the archive's type's (the type of the
    /// name a download will have; one macOS doesn't know, such as RAR
    /// without an app that declares it, the generic archive's).
    @MainActor var image: NSImage? {
        switch self {
        case .folder, .enclosingFolder:
            return Self.folderImage
        case .archive(let url):
            let ext = DownloadName.finalExtension(of: url)
            if let known = Self.archiveImages[ext] { return known }
            let type = UTType(filenameExtension: ext).flatMap { $0.isDynamic ? nil : $0 } ?? .archive
            let image = Self.large(NSWorkspace.shared.icon(for: type))
            Self.archiveImages[ext] = image
            return image
        case .symbol:
            return nil
        }
    }

    @MainActor private static let folderImage = large(NSWorkspace.shared.icon(for: .folder))
    @MainActor private static var archiveImages: [String: NSImage] = [:]

    /// The icon at the size of its largest pictures: SwiftUI draws an
    /// `NSImage` from the representation that fits its own size (32 pt for
    /// these), blurred when scaled up to a tile.
    private static func large(_ icon: NSImage) -> NSImage {
        let copy = icon.copy() as? NSImage ?? icon
        copy.size = NSSize(width: 512, height: 512)
        return copy
    }
}

/// Tile for ".." or a subfolder. Subfolders show up to three thumbnails of
/// their first media files fanned over the folder icon, like Finder. The list
/// view's rows show it small.
struct FolderTile: View {
    /// nil for the ".." tile (no previews).
    let folder: URL?
    let side: CGFloat
    /// The cursor is on it (the ring).
    let isSelected: Bool
    /// Marked: tinted, with a checkmark.
    var isMarked = false
    var icon: FolderIcon = .folder
    /// Nothing below it is a photo or video: drawn greyed out.
    var isEmpty = false
    /// What the UI tests' state calls it ("folder", "archive", "drive").
    var kindLabel = "folder"
    /// A drive on the drives' level: its icon, nothing read from it (a
    /// network share would be walked for a preview).
    var previews = true
    /// An archive whose download isn't finished ("x.rar.part").
    var unfinished: String? = nil

    /// A drive's icon, for an item of the drives' level (`/Volumes`): the
    /// startup disk (its link to "/") or another; nil for anything else.
    static func driveImage(_ url: URL) -> String? {
        guard BrowserModel.isDrivesLevel(url.deletingLastPathComponent()) else { return nil }
        // By name, not by following the link: asked on every redraw, and a
        // network share that doesn't answer would hold the main thread
        return url.lastPathComponent == startupDiskName ? "internaldrive.fill" : "externaldrive.fill"
    }

    /// The startup disk's name as /Volumes lists it ("Macintosh HD"), read once.
    private static let startupDiskName: String? =
        (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]))?.volumeName

    @EnvironmentObject var model: BrowserModel
    @Environment(\.colorSchemeContrast) private var contrast
    /// The pixels per point of the display the tile is on.
    @Environment(\.displayScale) private var scale
    @State private var previewImages: [NSImage]

    init(folder: URL?, side: CGFloat, isSelected: Bool, isMarked: Bool = false, icon: FolderIcon = .folder,
         isEmpty: Bool = false, kindLabel: String = "folder", previews: Bool = true, unfinished: String? = nil) {
        self.folder = folder
        self.side = side
        self.isSelected = isSelected
        self.isMarked = isMarked
        self.icon = icon
        self.isEmpty = isEmpty
        self.kindLabel = kindLabel
        self.previews = previews
        self.unfinished = unfinished
        // Scrolled back into view: its previews at once from memory, not a
        // bare folder that fills in again
        let files = previews ? folder.flatMap(FolderPreviewCache.shared.knownFiles(in:)) ?? [] : []
        let images = files.compactMap { ThumbnailCache.previews.cached(for: $0, side: side * 0.4, modified: nil) }
        _previewImages = State(initialValue: images.count == files.count ? images : [])
    }

    var body: some View {
        ZStack {
            if let image = icon.image {
                // macOS's icons have room around the shape: drawn larger
                // than a symbol to look as large
                let share = shownPreviews.isEmpty ? (small ? 0.85 : 0.6) : (small ? 1 : 0.7)
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: side * share, height: side * share)
                if icon == .enclosingFolder {
                    // On the folder's front, the size of the Downloads arrow,
                    // near white with a blue shadow: clear on the light blue
                    // in either appearance (the folder icon is the same in both)
                    Image(systemName: "arrow.up.circle")
                        .font(.system(size: side * share * 0.3, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .shadow(color: Color(red: 0.05, green: 0.3, blue: 0.55).opacity(0.35),
                                radius: side * share * 0.008, y: side * share * 0.004)
                        .offset(y: side * share * 0.066)
                }
            } else if case .symbol(let name) = icon {
                Image(systemName: name)
                    .font(.system(size: side * (shownPreviews.isEmpty ? (small ? 0.6 : 0.36) : (small ? 0.75 : 0.5))))
                    .foregroundStyle(Color.accentColor)
            }
            if !shownPreviews.isEmpty { fan }
        }
        .saturation(isEmpty ? 0 : 1)
        .opacity(isEmpty ? (contrast == .increased ? 0.7 : 0.4) : 1)
        .tileChrome(side: side, isSelected: isSelected, isMarked: isMarked, unfinished: unfinished)
        .accessibilityElement(children: .ignore)
        // The label ("name, kind") comes from the grid's cell; the UI tests
        // read the tile's state here
        .accessibilityValue(test: "\(TileChrome.selectionLabel(isSelected || isMarked)), \(folder == nil ? "parent folder" : isEmpty ? "empty \(kindLabel)" : kindLabel), \(shownPreviews.count) previews"
                                + (unfinished != nil ? ", unfinished" : ""),
                            spoken: TileChrome.spokenState(marked: isMarked))
        // Again after a change made inside the folder (trash, rename): what
        // it previews may have gone; and at a larger size or on a sharper
        // display, sharper previews.
        .task(id: FolderKey(folder: folder, changes: folder.map(model.changes(of:)) ?? 0, side: side, scale: scale,
                            previews: model.folderPreviews)) {
            await loadPreviews()
        }
    }

    /// The previews on screen: none while Settings turns them off.
    private var shownPreviews: [NSImage] { model.folderPreviews ? previewImages : [] }

    /// A list row's preview: the thumbnails take more of it, or they would
    /// be specks
    private var small: Bool { side < 60 }

    /// Thumbnails fanned out over the lower part of the folder body.
    private var fan: some View {
        let thumb = side * (small ? 0.5 : 0.34)
        let angles: [Double] = shownPreviews.count == 1 ? [0] : shownPreviews.count == 2 ? [-7, 7] : [-10, 0, 10]
        return ZStack {
            ForEach(Array(shownPreviews.enumerated()), id: \.offset) { i, image in
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: thumb, height: thumb * 0.75)
                    .clipped()
                    .border(Color.white, width: small ? 1 : 2)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    .rotationEffect(.degrees(angles[i]))
                    .offset(x: CGFloat(angles[i]) * side * 0.012)
            }
        }
        .offset(y: side * 0.06)
    }

    private func loadPreviews() async {
        // (what the tile shows stays until the new previews are there: no flicker)
        guard previews, let folder else { previewImages = []; return }
        var files = await FolderPreviewCache.shared.files(in: folder)
        if files.isEmpty {
            let found = await FolderPreviewCache.shared.containsMedia(folder)
            guard !Task.isCancelled else { return }
            // (not known: the walk gave up, not greyed)
            if let found { model.noteFolder(folder, empty: !found) }
            guard found == true else { previewImages = []; return }
            // Media below but none listed: listed again once (the cache let
            // an older listing go); an archive holding them gives none
            files = await FolderPreviewCache.shared.files(in: folder)
            guard !Task.isCancelled else { return }
        } else {
            model.noteFolder(folder, empty: false)
        }
        // Turned off in Settings: whether it is empty, no thumbnails
        guard model.folderPreviews else { return }
        await showPreviews(of: files)
    }

    private func showPreviews(of files: [URL]) async {
        let thumbSide = side * 0.4, scale = scale
        // Requested together: on a network volume one after another would
        // take three round-trips.
        let loaded = await withTaskGroup(of: (Int, NSImage?).self) { group in
            for (i, file) in files.enumerated() {
                group.addTask {
                    // The date the listing read along (usually no extra trip;
                    // else one, on a dispatch thread): a picture replaced
                    // under the same name gets a new preview
                    let modified = ArchivePath.isInside(file) ? nil : await Blocking.modificationDate(of: file)
                    return (i, await ThumbnailCache.previews.thumbnail(for: file, side: thumbSide, scale: scale, modified: modified))
                }
            }
            var byIndex: [Int: NSImage] = [:]
            for await (i, image) in group { byIndex[i] = image }
            return byIndex
        }
        guard !Task.isCancelled else { return }
        previewImages = files.indices.compactMap { loaded[$0] }
    }
}

private struct FolderKey: Hashable {
    let folder: URL?
    let changes: Int
    let side: CGFloat
    let scale: CGFloat
    let previews: Bool
}

/// Which files each folder tile previews, remembered per folder: scrolling
/// recreates tiles, going back (out of a search, up a folder) shows the same
/// folders again, and listing them anew on a network share each time would
/// compete with the thumbnails. The same for whether a folder holds any
/// media at all (a walk of the whole tree when it doesn't).
/// Kept as long as the folder's modification date stays the same: checked
/// (one stat, off the main thread) when a tile asks and the last check is
/// older than `recheckAfter`. A folder's date changes with what it holds
/// directly, not with what changes deeper down; the app's own changes forget
/// the folders around them (`forget`).
@MainActor
final class FolderPreviewCache {
    static let shared = FolderPreviewCache()

    /// What is known of one folder, the folder's date it was found with
    /// (nil: not known, as for what a search learnt: it holds only until
    /// the next check) and when that was checked.
    @MainActor
    final class Known<Value>: NSObject {
        let value: Value
        var stamp: Date?
        var checked: Date
        init(_ value: Value, stamp: Date?) {
            self.value = value
            self.stamp = stamp
            checked = Date()
        }
    }

    private let files = NSCache<NSString, Known<[URL]>>()
    /// nil: too many items to tell (`MediaFound.tooMany`), not walked
    /// again until the folder changes.
    private let hasMedia = NSCache<NSString, Known<Bool?>>()
    let recheckAfter: TimeInterval

    init(recheckAfter: TimeInterval = 30) {
        self.recheckAfter = recheckAfter
        files.countLimit = 4096
        hasMedia.countLimit = 8192
    }

    private func key(_ folder: URL) -> NSString { BrowserModel.canonicalPath(folder) as NSString }

    /// Counts the forgets: a listing read before one isn't kept.
    private var generation = 0
    /// Listings under way, shared by the tiles that wait for them; one
    /// nobody waits for any more is stopped.
    private var running: [NSString: (task: Task<Listed, Never>, waiters: Int)] = [:]
    private typealias Listed = (files: [URL], stamp: Date?, media: BrowserModel.MediaFound)

    /// The folder's modification date (inside an archive: none, the archive's
    /// index is kept by its own version).
    nonisolated static func stamp(of folder: URL) async -> Date? {
        guard !ArchivePath.isInside(folder) else { return .distantPast }
        return await Blocking.modificationDate(of: folder, fresh: true)
    }

    /// Whether what is known still holds: checked lately, or the folder's date unchanged.
    private func holds<Value>(_ known: Known<Value>, for folder: URL) async -> Bool {
        if Date().timeIntervalSince(known.checked) < recheckAfter { return true }
        let now = await Self.stamp(of: folder)
        // (a date taken now would hide a change made since it was found)
        guard let now, known.stamp == now else { return false }
        known.checked = Date()
        return true
    }

    /// The files known for the folder, without reading anything (a tile
    /// shows them at once; `files(in:)` checks them).
    func knownFiles(in folder: URL) -> [URL]? {
        files.object(forKey: key(folder))?.value
    }

    func files(in folder: URL) async -> [URL] {
        let key = key(folder)
        if let known = files.object(forKey: key) {
            if await holds(known, for: folder) { return known.value }
            if files.object(forKey: key) === known { files.removeObject(forKey: key) }
            hasMedia.removeObject(forKey: key)
        }
        let started = generation
        let task: Task<Listed, Never>
        if let under = running[key] {
            task = under.task
            running[key]?.waiters += 1
        } else {
            // The date first: a change during the listing makes the next check list again
            task = Task.detached(priority: .utility) {
                let stamp = await Self.stamp(of: folder)
                let found = await BrowserModel.folderPreviews(in: folder)
                return (found.files, stamp, found.media)
            }
            running[key] = (task, 1)
        }
        // The path crosses to the cancel handler as a String (Sendable), an equal key again
        let path = key as String
        let found = await withTaskCancellationHandler { await task.value } onCancel: { Task { @MainActor in self.leave(path as NSString, task) } }
        let current = generation == started
        if running[key]?.task == task, !task.isCancelled { running[key] = nil }
        if current, !task.isCancelled {
            // Nothing found and not known why (a large ".tar.gz" not opened
            // yet, an archive still locked): asked again next time
            if case .notKnown = found.media, found.files.isEmpty {} else {
                files.setObject(Known(found.files, stamp: found.stamp), forKey: key)
            }
            // The same walk tells whether it holds media: not walked twice
            let media: Bool?? = switch found.media {
            case .some: true
            case .none: false
            case .tooMany: .some(nil)
            case .notKnown: nil
            }
            if let media { hasMedia.setObject(Known(media, stamp: found.stamp), forKey: key) }
        }
        return found.files
    }

    private func leave(_ key: NSString, _ task: Task<Listed, Never>) {
        guard running[key]?.task == task else { return }
        running[key]?.waiters -= 1
        if running[key]?.waiters == 0 {
            task.cancel()
            running[key] = nil
        }
    }

    /// nil when cancelled before it knew.
    func containsMedia(_ folder: URL) async -> Bool? {
        let key = key(folder)
        if let known = hasMedia.object(forKey: key) {
            if await holds(known, for: folder) { return known.value }
            if hasMedia.object(forKey: key) === known { hasMedia.removeObject(forKey: key) }
        }
        let started = generation
        // The preview listing usually answers it already
        let listed = await files(in: folder)
        // (its walk told: walked whole, or too many items to tell)
        if listed.isEmpty, generation == started, let known = hasMedia.object(forKey: key) { return known.value }
        guard !listed.isEmpty else {
            guard let found = await BrowserModel.containsMedia(folder) else { return nil }
            if generation == started {
                hasMedia.setObject(Known(found, stamp: files.object(forKey: key)?.stamp), forKey: key)
                // Media below, yet no previews listed: the listing is older
                // than what arrived deeper down (a folder's date changes only
                // with what it holds directly), so the next ask lists again
                if found, files.object(forKey: key)?.value.isEmpty == true { files.removeObject(forKey: key) }
            }
            return found
        }
        if generation == started {
            hasMedia.setObject(Known(true, stamp: files.object(forKey: key)?.stamp), forKey: key)
        }
        return true
    }

    /// What a search's walk found out (it went through the folder anyway).
    func learn(_ folder: URL, hasMedia: Bool) {
        self.hasMedia.setObject(Known(hasMedia, stamp: nil), forKey: key(folder))
    }

    func learn(_ folder: URL, files: [URL]) {
        self.files.setObject(Known(files, stamp: nil), forKey: key(folder))
    }

    func forgetAll() {
        generation += 1
        running.removeAll()
        files.removeAllObjects()
        hasMedia.removeAllObjects()
    }

    /// Forget what is known about these folders (canonical paths).
    func forget(_ paths: [String]) {
        generation += 1
        for path in paths { running[path as NSString] = nil }
        for path in paths {
            files.removeObject(forKey: path as NSString)
            hasMedia.removeObject(forKey: path as NSString)
        }
    }
}

/// The files of a folder that aren't pictures, videos or archives, by name
/// and size, under the grid.
struct OtherFilesList: View {
    let files: [OtherFile]

    var body: some View {
        // Lazy: a camera folder can hold thousands of sidecar files
        LazyVStack(alignment: .leading, spacing: 4) {
            Divider().padding(.bottom, 6)
            Text("Other files, not pictures or videos")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(files) { file in
                HStack(spacing: 8) {
                    Image(nsImage: Self.icon(for: file))
                        .resizable()
                        .frame(width: 16, height: 16)
                    Text(file.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 12)
                    if let size = file.byteSize {
                        Text(FileSize.short(size))
                            .monospacedDigit()
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .modifier(OtherFileInteractions(file: file))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("other.\(file.name)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("otherFiles")
    }

    /// The icon of the file's type (no file system access: also fast on a
    /// network share, also for a file inside an archive), made once per
    /// extension: every row asks on every redraw.
    @MainActor
    static func icon(for file: OtherFile) -> NSImage {
        let ext = file.url.pathExtension.lowercased()
        if let icon = icons[ext] { return icon }
        let icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        icons[ext] = icon
        return icon
    }
    @MainActor private static var icons: [String: NSImage] = [:]
}

/// What an other file's row does: the context menu (rename, reveal, trash)
/// and dragging onto a folder, the other pane or the Finder. Nothing inside
/// an archive changes.
struct OtherFileInteractions: ViewModifier {
    let file: OtherFile
    @EnvironmentObject var model: BrowserModel
    /// Whether "Open" is offered (`LiveFiles.canOpen`: a web location to an
    /// http(s) address), looked up off the main thread when the row comes
    /// up: the web location is read.
    @State private var openable = false

    func body(content: Content) -> some View {
        let changeable = !ArchivePath.isInside(file.url)
        content
            .task(id: file.url) {
                guard changeable else { return }
                let url = file.url
                openable = await Blocking.run(.utility) { LiveFiles.canOpen(url) }
            }
            // Inside an archive there is no file to hand over: the drag carries nothing
            .onDrag { changeable ? TileDrag.provider(file: file.url, paths: [file.url.path]) : NSItemProvider() }
            // Only a web location opens (its http(s) address, in the browser);
            // no other file is handed to another app
            .modifier(Clicks(single: {}, double: { if openable { model.open(file) } }))
            .contextMenu {
                UndoMenuItems(history: model.undoHistory, model: model)
                if changeable {
                    if openable {
                        Button("Open") { model.open(file) }
                        Divider()
                    }
                    Button("Rename…") { model.beginRename(file) }
                }
                Button("Reveal in Finder") { model.reveal(file) }
                if changeable {
                    Button("Move to Trash…") { model.moveToTrash(file) }
                }
            }
    }
}

/// A tile as a drag source (its file, for folder tiles and the Finder) and,
/// for a folder tile or "..", a drop target: what is dropped moves into it
/// (copied when on another volume). Nothing inside archives takes part.
struct TileDrag: ViewModifier {
    let entry: GridEntry
    @EnvironmentObject var model: BrowserModel
    @State private var targeted = false

    /// Marks drags that start on a tile, so the window's drop zones
    /// (Browse / Slideshow) stay out of the way; carries every item dragged.
    static let type = UTType(exportedAs: "art.haushoppe.schnellbild.tile")

    /// Whether a drag starting now is the user's: the left mouse button is
    /// held. On macOS 26 SwiftUI now and then starts a second drag of the
    /// tile just dropped, a moment after the drop, with no button held (CI
    /// test log: "drag [b.jpg] buttons=0" before the mouse came up); its own
    /// drop would move the file again once an Undo has brought it back, or
    /// ask whether to keep both copies. Such a drag carries nothing (an
    /// empty item provider): no drop target takes it.
    static var byTheUser: Bool { NSEvent.pressedMouseButtons & 1 != 0 }

    /// What a drag carries: `make`'s provider when the user started it
    /// (`byTheUser`), else an empty one.
    static func provider(_ make: () -> NSItemProvider) -> NSItemProvider {
        guard byTheUser else { return NSItemProvider() }
        dragStarted = true
        return make()
    }

    /// A drag of the user's began during the mouse press under way.
    private static var dragStarted = false
    private static var monitor: Any?

    /// The mouse's drag events that reach the app after a drag's drop, with
    /// the button already up, are left out: the drop ends a drag before the
    /// app has the press's last drag events and its mouse up (CI test log:
    /// "drop into the pane" 0.5 to 1.3 s before "mouse up"), and from such
    /// an event SwiftUI starts the second drag (`byTheUser`). That drag's
    /// session never sees a mouse up, as the one it waits for came before
    /// it began, and takes every key typed until Esc ends it (CI: D after a
    /// drop into the other pane reached no key handler). Drag events while
    /// the button is held, and those of a press with no drag, are the
    /// views'.
    static func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged]) { event in
            let dragging = event.type == .leftMouseDragged
            let pressed = event.type == .leftMouseDown
            let leftOut = MainActor.assumeIsolated { () -> Bool in
                // A new press: no tile drag of the app's is under way
                if pressed { current = nil }
                guard dragging else { dragStarted = false; return false }
                guard dragStarted, !byTheUser else { return false }
                BrowserModel.testLog("\(Date().timeIntervalSince1970) drag event after the drop left out")
                return true
            }
            return leftOut ? nil : event
        }
    }

    /// A tile's or other file's drag: `file` for the Finder, and `paths`
    /// (every item it carries) for the app's own drop targets (nil: none
    /// of them takes it).
    static func provider(file: URL, paths: [String]?) -> NSItemProvider {
        provider { ownProvider(file: file, paths: paths) }
    }

    /// The provider of a drag of the app's: `paths` kept here with a new
    /// token (`current`), the token on the drag.
    static func ownProvider(file: URL, paths: [String]?) -> NSItemProvider {
        let provider = NSItemProvider(object: file as NSURL)
        if let paths {
            let token = UUID().uuidString
            current = (token, paths)
            provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { done in
                done(Data(token.utf8), nil)
                return nil
            }
        }
        return provider
    }

    /// The tile drag of the app's under way: its token and the paths it
    /// carries. Another app can offer data of the tile type on its own
    /// drag, never this token: what a drop moves comes from here.
    private(set) static var current: (token: String, paths: [String])?

    /// Whether a drag is the app's own tile drag (by its type, while one of
    /// the app's is under way): only these move; any other drag carrying
    /// files goes to the window's drop zones, which only open.
    static func isOwn(_ info: DropInfo) -> Bool {
        current != nil && info.hasItemsConforming(to: [type])
    }

    /// Whether the tile drag under way carries an item that isn't in
    /// `folder` already: dropped there, something moves (the pane's "Into"
    /// hint shows only then).
    static func movesInto(_ folder: URL?) -> Bool {
        guard let folder, let current else { return false }
        let target = BrowserModel.canonicalPath(folder)
        return current.paths.contains { BrowserModel.canonicalPath(URL(fileURLWithPath: $0).deletingLastPathComponent()) != target }
    }

    /// The files of a tile drag (every marked item it carries). Only drags
    /// from the app's own tiles are taken this way (their token matches
    /// `current`); a drop from the Finder or another app goes to the
    /// window's drop zones (browse / slideshow), never moves.
    static func loadURLs(_ providers: [NSItemProvider], then use: @escaping @MainActor ([URL]) -> Void) {
        guard let own = providers.first(where: { $0.hasItemConformingToTypeIdentifier(type.identifier) }) else { return }
        own.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
            let token = data.flatMap { String(data: $0, encoding: .utf8) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let token, let current, current.token == token else { return }
                    Self.current = nil
                    use(current.paths.map { URL(fileURLWithPath: $0) })
                }
            }
        }
    }

    /// Inside an archive (not the archive itself, which drags like a file).
    private var inArchive: Bool { ArchivePath.isInside(entry.url) }
    /// ".." and what lies inside an archive don't drag (".." is the folder
    /// around the one shown; an archive's items have no file of their own).
    private var drags: Bool { entry.kind != .parent && !inArchive }
    private var acceptsDrops: Bool {
        (entry.kind == .folder || entry.kind == .parent) && !inArchive && !entry.isArchive
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 3)
                }
            }
            .modifier(TileDragSource(entry: entry, drags: drags))
            .modifier(FolderDrop(entry: entry, accepts: acceptsDrops, targeted: $targeted))
    }
}

/// What a tile or a list row does: click (⌘ / ⇧ mark), double click (open),
/// drag (onto folders, the other pane, the Finder), the context menu.
struct EntryInteractions: ViewModifier {
    let entry: GridEntry
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var window: WindowModel

    /// This tile's or row's own: a grid tile and the list row of the same
    /// item are on screen together while the view switches (SwiftUI places
    /// the new rows before the old tiles go), and one going must not take
    /// the other's frame or hover with it.
    @State private var instance = UUID()
    private var key: ModifierClicks.Key {
        ModifierClicks.Key(pane: ObjectIdentifier(model), path: entry.canonicalPath, instance: instance)
    }

    private func hover() {
        let entry = entry, model = model
        ModifierClicks.enter(key) { flags in
            // Not on the grid kept under the full view or a slideshow
            guard model.mode == .grid, model.slideshow == nil else { return }
            model.searchFocused = false
            model.click(entry, command: flags.contains(.command), shift: flags.contains(.shift))
        }
    }

    func body(content: Content) -> some View {
        content
            .modifier(TileDrag(entry: entry))
            // ⌘- and ⇧-clicks are ModifierClicks'
            .modifier(Clicks(single: {
                guard NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty else { return }
                model.searchFocused = false
                model.click(entry, command: false, shift: false)
            }, double: {
                guard NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty else { return }
                model.searchFocused = false
                guard model.select(entry) else { return }
                model.activateSelection()
            }))
            // SwiftUI's tap gestures don't fire while ⌘ is held: ⌘- and
            // ⇧-clicks go to the tile under the pointer at mouse-down
            .onHover { inside in
                if inside { hover() } else { ModifierClicks.leave(key) }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                let entry = entry, model = model
                ModifierClicks.place(key, frame: frame, in: window, action: { flags in
                    guard model.mode == .grid, model.slideshow == nil else { return }
                    model.searchFocused = false
                    model.click(entry, command: flags.contains(.command), shift: flags.contains(.shift))
                })
            }
            .onDisappear { ModifierClicks.remove(key) }
            .contextMenu {
                UndoMenuItems(history: model.undoHistory, model: model)
                if entry.kind != .parent {
                    if entry.kind == .folder {
                        Button("Start Slideshow of This Folder") {
                            model.select(entry)
                            model.startSlideshow(over: entry.browseURL)
                        }
                        Button(Bookmarks.shared.contains(entry.browseURL) ? "Remove Bookmark" : "Add Bookmark") {
                            Bookmarks.shared.toggle(entry.browseURL)
                        }
                        // The dual pane: this folder (or archive) in the other half
                        if window.dual, let other = window.panes.first(where: { $0 !== model }) {
                            Button("Open in Other Pane") { other.open(folder: entry.browseURL) }
                        }
                    }
                    // Inside an archive nothing is changed
                    if model.canRename(entry) {
                        Button("Rename…") {
                            guard model.select(entry) else { return }
                            model.beginRename()
                        }
                    }
                    Button("Get Info") { model.getInfo(entry) }
                    if entry.isMedia {
                        Button("Sort by Distance from Here") { model.sortByDistance(from: entry) }
                    }
                    Button("Reveal in Finder") {
                        guard model.select(entry) else { return }
                        model.revealInFinder()
                    }
                    if model.canChange(entry) {
                        Button("Move to Trash…") {
                            // The marked items when this is one of them, else this one
                            if !model.isMarked(entry) { model.clearMarks() }
                            guard model.select(entry) else { return }
                            model.moveSelectionToTrash()
                        }
                    }
                }
            }
    }
}

/// The drag of a tile: the file for the Finder, and for the app's own drop
/// targets every marked item along (when the dragged tile is marked).
private struct TileDragSource: ViewModifier {
    let entry: GridEntry
    let drags: Bool
    @EnvironmentObject var model: BrowserModel

    func body(content: Content) -> some View {
        if drags {
            content.onDrag {
                let paths = model.isMarked(entry) ? model.actionEntries.map(\.url.path) : [entry.url.path]
                BrowserModel.testLog("\(Date().timeIntervalSince1970) drag \(paths.map { ($0 as NSString).lastPathComponent }) buttons=\(NSEvent.pressedMouseButtons)")
                return TileDrag.provider(file: entry.url, paths: paths)
            }
        } else {
            content
        }
    }
}

/// The drop target of a tile, for the app's own tile drags only. A folder
/// tile (or "..") takes what is dropped into it; any other tile passes it on
/// to the pane's folder (the dual pane: dragged across from the other pane),
/// but not while results are shown (their folder is not the one searched).
/// Every tile has one, so ⌘-clicks meet the same views on every tile.
private struct FolderDrop: ViewModifier {
    let entry: GridEntry
    let accepts: Bool
    @Binding var targeted: Bool
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var window: WindowModel

    func body(content: Content) -> some View {
        content.onDrop(of: [TileDrag.type, .fileURL],
                       delegate: TileDropDelegate(entry: entry, accepts: accepts, targeted: $targeted, model: model, window: window))
    }
}

/// A folder tile outlines itself; any other tile outlines the pane (its
/// folder takes the drop). A drag from the Finder goes on to the window's
/// zones (`FinderDrop`).
private struct TileDropDelegate: DropDelegate {
    let entry: GridEntry
    let accepts: Bool
    @Binding var targeted: Bool
    let model: BrowserModel
    let window: WindowModel

    private func over(_ on: Bool) {
        if accepts {
            targeted = on
            if on { model.dropIntoFolderTargeted = false }
        } else {
            model.dropIntoFolderTargeted = on && TileDrag.movesInto(model.paneDropFolder)
        }
    }

    func validateDrop(info: DropInfo) -> Bool {
        FinderDrop.isFromFinder(info) || TileDrag.isOwn(info)
    }
    func dropEntered(info: DropInfo) {
        if FinderDrop.isFromFinder(info) { FinderDrop.update(window) } else { over(true) }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        if FinderDrop.isFromFinder(info) { FinderDrop.update(window); return DropProposal(operation: .copy) }
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) {
        if FinderDrop.isFromFinder(info) { window.dropZone = nil } else { over(false) }
    }
    func performDrop(info: DropInfo) -> Bool {
        if FinderDrop.isFromFinder(info) { return FinderDrop.perform(info, window) }
        over(false)
        model.dropIntoFolderTargeted = false
        let target = accepts ? entry.browseURL : model.paneDropFolder
        guard let folder = target, ArchivePath.split(folder) == nil else { return false }
        BrowserModel.testLog("\(Date().timeIntervalSince1970) drop onto \(folder.lastPathComponent)")
        TileDrag.loadURLs(info.itemProviders(for: [TileDrag.type])) { urls in model.move(urls, into: folder) }
        return true
    }
}

/// Tells `ModifierClicks` where a pane's grid or list can be seen: its
/// scroll view's frame less the bars laid over it (its safe area insets).
struct ClickableArea: ViewModifier {
    let pane: ObjectIdentifier
    let view: String

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { proxy in
                let frame = proxy.frame(in: .global), insets = proxy.safeAreaInsets
                return CGRect(x: frame.minX + insets.leading, y: frame.minY + insets.top,
                              width: max(frame.width - insets.leading - insets.trailing, 0),
                              height: max(frame.height - insets.top - insets.bottom, 0))
            } action: { rect in
                ModifierClicks.show(pane, view: view, rect: rect)
            }
            .onDisappear { ModifierClicks.show(pane, view: view, rect: nil) }
    }
}

/// Tells `ModifierClicks` where a bar or header lies over a pane's tiles:
/// a ⌘- or ⇧-click there is the bar's.
struct CoversTiles: ViewModifier {
    let pane: ObjectIdentifier
    let view: String

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                ModifierClicks.cover(pane, view: view, rect: rect)
            }
            .onDisappear { ModifierClicks.cover(pane, view: view, rect: nil) }
    }
}

/// A click and a double click on a view: one tap gesture for every click,
/// told apart by the click count the event carries (`NSEvent.clickCount`,
/// counted where the click is made, by the system's double-click interval
/// and distance, whatever the app is busy with; `ModifierClicks` reads it
/// before the view gets the event). `single` runs on every click, at once
/// (not after the double-click interval: a key pressed right after the
/// click finds it done), `double` after it on a double click's second one.
/// Not SwiftUI's `onTapGesture(count: 2)`, which pairs two taps itself and
/// lets double clicks through as two single ones now and then (seen on CI:
/// a folder or archive tile selected, not opened).
struct Clicks: ViewModifier {
    let single: () -> Void
    let double: () -> Void

    func body(content: Content) -> some View {
        // Simultaneous: the view's drag goes on working
        content.simultaneousGesture(TapGesture().onEnded {
            single()
            if ModifierClicks.clickCount == 2 { double() }
        })
    }
}

/// ⌘- and ⇧-clicks on tiles and rows. SwiftUI's tap gestures don't fire
/// while ⌘ is held, so a monitor acts on the tile the pointer is over (tiles
/// report it by hovering). It acts when the button comes up near where it
/// went down: a ⌘- or ⇧-drag of marked tiles still drags.
///
/// Only where the grid or list can be seen: tiles lie on under the search
/// bar, the status bar and the list's pinned header (and the lazy grid
/// keeps a few just outside), so each pane's grid or list reports where it
/// can be seen (`show`) and the bars and the header where they lie over it
/// (`cover`); a click on a bar or the header is left to it.
@MainActor
enum ModifierClicks {
    /// A tile or row on screen: its pane, its item (canonical path) and the
    /// view showing it (a tile and a row of the same item are two).
    struct Key: Hashable {
        let pane: ObjectIdentifier
        let path: String
        var instance: UUID? = nil
    }

    private static var hovered: (key: Key, action: (NSEvent.ModifierFlags) -> Void)?
    private static var pending: (action: (NSEvent.ModifierFlags) -> Void, flags: NSEvent.ModifierFlags, at: NSPoint)?
    private static var monitor: Any?
    /// The click count of the last left mouse button event (`Clicks`).
    private(set) static var clickCount = 0
    /// Where each tile or row on screen is (in the window's content, top
    /// left origin): the click goes to the one under the pointer even when
    /// the grid moved under a still pointer (a re-sort, a search batch, a
    /// scroll to the selection), which sends no hover.
    private static var frames: [Key: (frame: CGRect, pane: ObjectIdentifier, window: ObjectIdentifier, action: (NSEvent.ModifierFlags) -> Void)] = [:]
    /// Per pane, where its grid or list can be seen (same space as the
    /// frames), by the view that said so; and what lies over its top (the
    /// list's header).
    private static var visible: [ObjectIdentifier: (view: String, rect: CGRect)] = [:]
    private static var covered: [ObjectIdentifier: [String: CGRect]] = [:]

    static func enter(_ key: Key, action: @escaping (NSEvent.ModifierFlags) -> Void) {
        hovered = (key, action)
    }
    static func leave(_ key: Key) {
        if hovered?.key == key { hovered = nil }
    }
    /// Told on every move of the tile (scrolling): the action is made only
    /// for a tile not placed yet (the same key is the same item in the same view).
    static func place(_ key: Key, frame: CGRect, in window: WindowModel,
                      action: @autoclosure () -> (NSEvent.ModifierFlags) -> Void) {
        if frames[key] != nil { frames[key]?.frame = frame; return }
        frames[key] = (frame, key.pane, ObjectIdentifier(window), action())
    }
    static func remove(_ key: Key) {
        frames[key] = nil
        leave(key)
    }

    /// A pane's grid or list (`view`) can be seen in `rect`; nil: it is gone
    /// (only the view that said so takes it back: the next may be there already).
    static func show(_ pane: ObjectIdentifier, view: String, rect: CGRect?) {
        if let rect { visible[pane] = (view, rect) } else if visible[pane]?.view == view { visible[pane] = nil }
    }

    /// What lies over a pane's tiles (`view`: the search bar, the status
    /// bar, the list's pinned header); nil: it is gone.
    static func cover(_ pane: ObjectIdentifier, view: String, rect: CGRect?) {
        covered[pane, default: [:]][view] = rect
    }

    private static func isCovered(_ point: CGPoint, in pane: ObjectIdentifier) -> Bool {
        covered[pane]?.values.contains { $0.contains(point) } == true
    }

    /// Whether a point of a pane can be clicked through to its tiles.
    private static func seen(_ point: CGPoint, in pane: ObjectIdentifier) -> Bool {
        !isCovered(point, in: pane) && (visible[pane]?.rect.contains(point) ?? true)
    }

    /// The tile under a point of a browser window, by the frames its tiles
    /// reported, where the grid or list can be seen; nil also when the point
    /// lies on a bar or a header over them (`overTiles` false then).
    static func tile(at point: CGPoint, in window: ObjectIdentifier) -> (action: ((NSEvent.ModifierFlags) -> Void)?, overTiles: Bool) {
        let hit = frames.values.first { $0.window == window && $0.frame.contains(point) && seen(point, in: $0.pane) }
        if let hit { return (hit.action, true) }
        // On no tile: in a grid or list (the hovered one goes on), or on what lies over it
        let panes = Set(frames.values.filter { $0.window == window }.map(\.pane))
        let overTiles = panes.isEmpty || panes.contains { pane in
            visible[pane]?.rect.contains(point) == true && !isCovered(point, in: pane)
        }
        return (nil, overTiles)
    }

    private static func tile(at event: NSEvent) -> (action: ((NSEvent.ModifierFlags) -> Void)?, overTiles: Bool) {
        guard let content = event.window?.contentView, let window = WindowModel.of(event.window) else { return (nil, false) }
        let local = content.convert(event.locationInWindow, from: nil)
        let point = content.isFlipped ? local : NSPoint(x: local.x, y: content.bounds.height - local.y)
        return tile(at: point, in: ObjectIdentifier(window))
    }

    /// The grid moved under a still pointer (a key scrolled it): which tile
    /// is under it is known again once the pointer moves.
    static func forgetHover() { hovered = nil }

    static func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .scrollWheel]) { event in
            MainActor.assumeIsolated { handle(event) }
            return event
        }
    }

    private static func handle(_ event: NSEvent) {
        // Scrolled: the tile under the pointer is another one, known again
        // once the pointer moves
        if event.type == .scrollWheel { hovered = nil; return }
        clickCount = event.clickCount
        if event.type == .leftMouseDown {
            pending = nil
            let flags = event.modifierFlags.intersection([.command, .shift])
            guard !flags.isEmpty, WindowModel.of(event.window) != nil else { return }
            let found = tile(at: event)
            guard let action = found.action ?? (found.overTiles ? hovered?.action : nil) else { return }
            pending = (action, flags, event.locationInWindow)
            return
        }
        guard let click = pending else { return }
        pending = nil
        let moved = hypot(event.locationInWindow.x - click.at.x, event.locationInWindow.y - click.at.y)
        if moved < 4 { click.action(click.flags) }
    }
}

