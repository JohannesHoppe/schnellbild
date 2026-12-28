import SwiftUI

/// One action on disk the app did, as it can be undone and redone: a
/// rename, a move to the Trash, a move or copy into a folder, a new folder.
struct UndoStep {
    enum Kind { case rename, trash, move, copy, newFolder }
    /// Each part carries the identity of the item where it lies now (after
    /// the action for Undo, before it for Redo): Undo and Redo act only on
    /// that very item, never on another one that took its name.
    enum Part: Sendable {
        case moved(URL, to: URL, identity: ItemIdentity?)
        /// `to` is the copy.
        case copied(URL, to: URL, identity: ItemIdentity?)
        /// Where it lay, and where it lies in the Trash.
        case trashed(URL, inTrash: URL, identity: ItemIdentity?)
        /// A folder the app made (its identity with its contents: empty).
        case created(URL, identity: ItemIdentity?)
    }
    let kind: Kind
    var parts: [Part]
}

/// Which item lies at a place: its volume and file number (the same item
/// keeps them through renames and moves on its volume). For a copy also
/// what it holds, so undoing the copy never trashes what was edited or put
/// into it later, and a move to another volume removes only what it copied.
struct ItemIdentity: Sendable, Equatable {
    let device: UInt64
    let inode: UInt64
    var contents: Int?

    /// The item at `url` (a link as the link); with `withContents` what it
    /// holds too: a file's size and modification date, for a folder those
    /// of every file in it by its relative path. `exact`: the dates to the
    /// nanosecond where the volume is this Mac's own, to compare an item
    /// with itself a moment later.
    static func of(_ url: URL, withContents: Bool = false, exact: Bool = false) -> ItemIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        var identity = ItemIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino))
        if withContents {
            var hasher = Hasher()
            let exact = exact && isLocal(url)
            if (info.st_mode & S_IFMT) == S_IFDIR { combineContents(of: url, exact: exact, into: &hasher) } else { combine(info, exact: exact, into: &hasher) }
            identity.contents = hasher.finalize()
        }
        return identity
    }

    /// Whether the item called `name` in an opened folder is this one.
    func isItem(_ name: String, in folder: Int32) -> Bool {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0
            && device == UInt64(UInt32(bitPattern: info.st_dev)) && inode == UInt64(info.st_ino)
    }

    /// Whether the item's folder lies on a volume of this Mac, not a share.
    private static func isLocal(_ url: URL) -> Bool {
        var volume = statfs()
        return statfs(url.deletingLastPathComponent().path, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0
    }

    /// A file's size and modification date. The date in whole seconds unless
    /// `exact`: a share may keep it coarser than the Mac that has just set it.
    private static func combine(_ info: stat, exact: Bool, into hasher: inout Hasher) {
        hasher.combine(info.st_size)
        hasher.combine(info.st_mtimespec.tv_sec)
        if exact { hasher.combine(info.st_mtimespec.tv_nsec) }
    }

    private static func combineContents(of folder: URL, exact: Bool, into hasher: inout Hasher) {
        // Every item by its path inside the folder, AppleDouble files ("._x")
        // too (links not followed). A folder's own date doesn't count: the
        // Finder writing its view settings changes it.
        var paths: [String] = []
        var files: [String: stat] = [:]
        let base = folder.standardizedFileURL.path
        var folders = [""]
        while let inner = folders.popLast() {
            // A folder that can't be read is no empty folder: a mark no name
            // can be keeps it from matching one
            guard let names = FolderWalk.names(in: inner.isEmpty ? base : base + "/" + inner) else {
                paths.append(inner + "/\u{0}unreadable")
                continue
            }
            for item in names {
                // The Finder's view settings, written when it shows the folder
                if item.name == ".DS_Store" { continue }
                let path = inner.isEmpty ? item.name : inner + "/" + item.name
                paths.append(path)
                if item.isFolder { folders.append(path); continue }
                var info = stat()
                if lstat(base + "/" + path, &info) == 0 { files[path] = info }
            }
        }
        for path in paths.sorted() {
            hasher.combine(path)
            if let info = files[path] { combine(info, exact: exact, into: &hasher) }
        }
        hasher.combine(paths.count)
    }

    /// Whether the item now at the place is the one recorded (`self`).
    func matches(_ current: ItemIdentity?) -> Bool {
        guard let current else { return false }
        return device == current.device && inode == current.inode && (contents == nil || contents == current.contents)
    }
}

/// Why an Undo or Redo left an item as it is.
enum UndoError: LocalizedError {
    /// Another item lies where the action put it.
    case notTheSame(String)
    /// A copied file was edited, or a copied folder holds other things now.
    case changed(String)
    /// A folder the app made isn't empty any more.
    case filled(String)
    /// Nothing lies where the item went in the Trash (emptied, put back).
    case goneFromTrash(String)
    /// An item couldn't be taken out of the Trash (the name taken, no
    /// permission, the volume gone): it is still in the Trash.
    case stillInTrash(String, reason: String)

    var errorDescription: String? {
        switch self {
        case .notTheSame(let name):
            return String(localized: "“\(name)” is no longer the item Schnellbild put there, so it stays as it is.")
        case .changed(let name):
            return String(localized: "“\(name)” has changed since it was copied, so it isn't moved to the Trash.")
        case .filled(let name):
            return String(localized: "“\(name)” isn't empty any more, so it isn't moved to the Trash.")
        case .goneFromTrash(let name):
            return String(localized: "“\(name)” is no longer in the Trash.")
        case .stillInTrash(let name, let reason):
            return String(localized: "“\(name)” couldn't be taken out of the Trash and is still there. \(reason)")
        }
    }
}

/// The window's undo and redo, as often as wanted: Edit → Undo / Redo
/// (⌘Z, ⇧⌘Z) and the top of the context menus.
@MainActor
final class FileHistory: ObservableObject {
    @Published private(set) var undoSteps: [UndoStep] = []
    @Published private(set) var redoSteps: [UndoStep] = []
    /// An undo or redo is being carried out: no second one meanwhile (both
    /// would act on the same items).
    @Published fileprivate(set) var running = false

    /// Counts the steps recorded (`putBack`).
    private(set) var recorded = 0
    /// Counts the steps undone, from when an Undo is carried out (not while
    /// its question is up).
    fileprivate(set) var undone = 0

    func record(_ step: UndoStep) {
        guard !step.parts.isEmpty else { return }
        undoSteps.append(step)
        redoSteps.removeAll()
        recorded += 1
    }

    /// A step taken off for an Undo or Redo the user said no to (the Trash
    /// question), back where it was: under a step recorded while the
    /// question was up. A Redo step goes when a step was recorded meanwhile
    /// (as recording drops the redo steps).
    fileprivate func putBack(_ step: UndoStep, undoing: Bool, at index: Int, recordedBefore: Int) {
        if undoing {
            undoSteps.insert(step, at: min(index, undoSteps.count))
        } else if recorded == recordedBefore {
            redoSteps.insert(step, at: min(index, redoSteps.count))
        }
    }

    /// Steps that touch what lies in `folder` go (the walkthrough's
    /// sample folder, removed at its end).
    func forget(inside folder: URL) {
        let root = BrowserModel.canonicalPath(folder)
        func touches(_ step: UndoStep) -> Bool {
            step.parts.contains { part in
                let places: [URL]
                switch part {
                case .moved(let from, let to, _), .copied(let from, let to, _): places = [from, to]
                case .trashed(let from, _, _): places = [from]
                case .created(let url, _): places = [url]
                }
                return places.contains { BrowserModel.isSameOrInside(BrowserModel.canonicalPath($0), root) }
            }
        }
        undoSteps.removeAll(where: touches)
        redoSteps.removeAll(where: touches)
    }

    /// Whether everything the next Undo touches lies in `folder`.
    func nextUndoStays(inside folder: URL) -> Bool {
        let root = BrowserModel.canonicalPath(folder)
        guard let step = undoSteps.last else { return false }
        return step.parts.allSatisfy { part in
            let places: [URL]
            switch part {
            case .moved(let from, let to, _), .copied(let from, let to, _): places = [from, to]
            case .trashed(let from, _, _): places = [from]
            case .created(let url, _): places = [url]
            }
            return places.allSatisfy { BrowserModel.isSameOrInside(BrowserModel.canonicalPath($0), root) }
        }
    }

    fileprivate func popUndo() -> UndoStep? { undoSteps.popLast() }
    fileprivate func popRedo() -> UndoStep? { redoSteps.popLast() }
    fileprivate func pushUndo(_ step: UndoStep) { undoSteps.append(step) }
    fileprivate func pushRedo(_ step: UndoStep) { redoSteps.append(step) }
}

extension BrowserModel {
    /// Undoes the newest action: a rename or move back, a copy to the
    /// Trash, a trashed item back out of the Trash to where it was.
    func undo() {
        Self.testLog("\(Date().timeIntervalSince1970) undo: \(undoHistory.undoSteps.last.map { "\($0.kind) \($0.parts.map { URL(fileURLWithPath: $0.source).lastPathComponent })" } ?? "nothing"), running \(undoHistory.running)")
        guard !undoHistory.running else { return }
        let place = undoHistory.undoSteps.count - 1
        guard let step = undoHistory.popUndo() else { return }
        run(step, undoing: true, from: place)
    }

    /// Does again what was undone last.
    func redo() {
        guard !undoHistory.running else { return }
        let place = undoHistory.redoSteps.count - 1
        guard let step = undoHistory.popRedo() else { return }
        run(step, undoing: false, from: place)
    }

    private func run(_ step: UndoStep, undoing: Bool, from place: Int) {
        let parts = undoing ? Array(step.parts.reversed()) : step.parts
        // What goes to the Trash (a copy, a new folder undone; a trash done
        // again) is asked for first, as every Move to Trash is; a no leaves
        // the step where it was
        let trashed = parts.compactMap { $0.trashedBy(undoing: undoing) }
        let consent: TrashConsent?
        if trashed.isEmpty {
            consent = nil
        } else {
            let recordedBefore = undoHistory.recorded
            guard let given = fileActions.askTrash(trashed.map(\.lastPathComponent), Self.trashDetail(step.kind, undoing: undoing)) else {
                undoHistory.putBack(step, undoing: undoing, at: place, recordedBefore: recordedBefore)
                return
            }
            consent = given
        }
        undoHistory.running = true
        if undoing { undoHistory.undone += 1 }
        let spy = fileActions.runsOffMain ? nil : fileActions
        let work: @Sendable () -> (done: [UndoStep.Part], changes: [FileChange], folders: [URL], copies: [UndoStep.Part], error: Error?) = {
            var done: [UndoStep.Part] = []
            var changes: [FileChange] = []
            var folders: [URL] = []
            /// Copies made by a move to another volume whose original couldn't
            /// be removed (`TransferError`): shown, and a whole one can be undone
            var copies: [UndoStep.Part] = []
            /// The item at `url` must be the one the step recorded; one it
            /// couldn't record can't be told from another, so it stays.
            func check(_ url: URL, _ identity: ItemIdentity?) throws {
                guard let identity else { throw UndoError.notTheSame(url.lastPathComponent) }
                let current = ItemIdentity.of(url, withContents: identity.contents != nil)
                if identity.matches(current) { return }
                if let current, current.device == identity.device, current.inode == identity.inode {
                    throw UndoError.changed(url.lastPathComponent)
                }
                throw UndoError.notTheSame(url.lastPathComponent)
            }
            func move(_ a: URL, _ b: URL) throws {
                // Never over something that took the name meanwhile
                let taken = if let spy { MainActor.assumeIsolated { spy.conflicts(b, a) } } else { LiveFiles.conflicts(b, a) }
                if taken {
                    throw RenameError.alreadyExists(b.lastPathComponent)
                }
                do {
                    if let spy { try MainActor.assumeIsolated { try spy.move(a, b) } } else { try LiveFiles.move(a, b) }
                } catch let error as TransferError {
                    folders.append(b.deletingLastPathComponent())
                    if case .originalKept = error { copies.append(.copied(a, to: b, identity: ItemIdentity.of(b, withContents: true))) }
                    throw error
                }
            }
            func trash(_ url: URL) throws -> URL? {
                // (asked above for every part that trashes)
                guard let consent else { throw CocoaError(.userCancelled) }
                if let spy { return try MainActor.assumeIsolated { try spy.trash(url, consent) } }
                return try LiveFiles.trash(url, consent)
            }
            for part in parts {
                do {
                    switch (part, undoing) {
                    case (.moved(let a, let b, let identity), true):
                        try check(b, identity)
                        try move(b, a); changes.append(.moved(b, to: a))
                        done.append(.moved(a, to: b, identity: ItemIdentity.of(a)))
                    case (.moved(let a, let b, let identity), false):
                        try check(a, identity)
                        try move(a, b); changes.append(.moved(a, to: b))
                        done.append(.moved(a, to: b, identity: ItemIdentity.of(b)))
                    case (.copied(let source, let copy, let identity), true):
                        try check(copy, identity)
                        _ = try trash(copy)
                        // (Redo copies that very source again, as it is then, not another item that took its name)
                        changes.append(.removed(copy)); done.append(.copied(source, to: copy, identity: ItemIdentity.of(source)))
                    case (.copied(let source, let copy, let identity), false):
                        try check(source, identity)
                        if let spy { try MainActor.assumeIsolated { try spy.copy(source, copy) } } else { try LiveFiles.copy(source, copy) }
                        folders.append(copy.deletingLastPathComponent())
                        done.append(.copied(source, to: copy, identity: ItemIdentity.of(copy, withContents: true)))
                    case (.created(let folder, let identity), true):
                        do { try check(folder, identity) } catch UndoError.changed { throw UndoError.filled(folder.lastPathComponent) }
                        _ = try trash(folder)
                        changes.append(.removed(folder)); done.append(.created(folder, identity: nil))
                    case (.created(let folder, _), false):
                        if let spy {
                            try MainActor.assumeIsolated {
                                if spy.conflicts(folder, folder.deletingLastPathComponent()) { throw RenameError.alreadyExists(folder.lastPathComponent) }
                                try spy.createFolder(folder)
                            }
                        } else {
                            if LiveFiles.conflicts(folder, folder.deletingLastPathComponent()) { throw RenameError.alreadyExists(folder.lastPathComponent) }
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                        }
                        folders.append(folder.deletingLastPathComponent())
                        done.append(.created(folder, identity: ItemIdentity.of(folder, withContents: true)))
                    case (.trashed(let original, let inTrash, let identity), true):
                        var info = stat()
                        guard lstat(inTrash.path, &info) == 0 else { throw UndoError.goneFromTrash(original.lastPathComponent) }
                        try check(inTrash, identity)
                        do {
                            try move(inTrash, original)
                        } catch {
                            throw UndoError.stillInTrash(original.lastPathComponent, reason: error.localizedDescription)
                        }
                        folders.append(original.deletingLastPathComponent())
                        done.append(.trashed(original, inTrash: inTrash, identity: ItemIdentity.of(original)))
                    case (.trashed(let original, _, let identity), false):
                        try check(original, identity)
                        // (in the Trash; a volume that doesn't say where gives no Undo, as the Trash itself)
                        let inTrash = try trash(original)
                        changes.append(.removed(original))
                        if let inTrash { done.append(.trashed(original, inTrash: inTrash, identity: ItemIdentity.of(inTrash))) }
                    }
                } catch {
                    return (done, changes, folders, copies, error)
                }
            }
            return (done, changes, folders, copies, nil)
        }
        onFiles(work) { [self] result in
            undoHistory.running = false
            // What was carried out can go the other way again
            let done = undoing ? Array(result.done.reversed()) : result.done
            if !done.isEmpty {
                let carried = UndoStep(kind: step.kind, parts: done)
                if undoing { undoHistory.pushRedo(carried) } else { undoHistory.pushUndo(carried) }
            }
            // A copy made instead of a move: undone as a copy
            if !result.copies.isEmpty { undoHistory.pushUndo(UndoStep(kind: .copy, parts: result.copies)) }
            // A step that failed (half way) keeps its other part to try
            // again, or is forgotten so the steps before it can be reached
            if let error = result.error {
                var rest = step.parts.filter { part in !done.contains { $0.source == part.source } }
                // The part that made a copy instead isn't tried again: its
                // name is taken by the copy now
                if error is TransferError, let failed = (undoing ? rest.last : rest.first)?.source {
                    rest.removeAll { $0.source == failed }
                }
                if fileActions.keepFailedUndo(error, !rest.isEmpty), !rest.isEmpty {
                    let left = UndoStep(kind: step.kind, parts: rest)
                    if undoing { undoHistory.pushUndo(left) } else { undoHistory.pushRedo(left) }
                }
            }
            let keep = selectedEntry?.url
            apply(result.changes)
            // The folder shown went along (its rename undone): follow it;
            // else what went to another folder leaves this one's listing
            followOrDrop(result.changes, keeping: keep)
            // What came back (out of the Trash, a copy made again) is read anew
            let folders = result.folders + result.changes.compactMap { change in
                change.destination.map { URL(fileURLWithPath: ($0 as NSString).deletingLastPathComponent, isDirectory: true) }
            }
            if !folders.isEmpty {
                notifyFolderChanges(folders)
                // Read again only when the folder shown (or a search or the
                // Atlas's subfolders over it) got something
                if let shown = folderURL, isFiltering || folders.contains(where: { BrowserModel.samePath($0, shown) })
                    || showsDeep && folders.contains(where: { BrowserModel.isSameOrInside(BrowserModel.canonicalPath($0), BrowserModel.canonicalPath(shown)) }) {
                    refresh(changed: folders)
                }
            }
        }
    }
}

extension BrowserModel {
    /// What the Trash prompt of an Undo or Redo says goes with it.
    fileprivate static func trashDetail(_ kind: UndoStep.Kind, undoing: Bool) -> String {
        switch (kind, undoing) {
        case (.copy, true): return String(localized: "Undo Copy moves what was copied to the Trash.")
        case (.newFolder, true): return String(localized: "Undo New Folder moves the new folder to the Trash.")
        default: return String(localized: "Redo Move to Trash moves what was taken out of the Trash back into it.")
        }
    }
}

extension UndoStep.Part {
    /// The item this part moves to the Trash when undone (`undoing`) or
    /// redone: a copy or a new folder undone, a trashed item trashed again.
    func trashedBy(undoing: Bool) -> URL? {
        switch (self, undoing) {
        case (.copied(_, let copy, _), true): return copy
        case (.created(let folder, _), true): return folder
        case (.trashed(let original, _, _), false): return original
        default: return nil
        }
    }

    /// The item's place before the action (to tell parts apart).
    var source: String {
        switch self {
        case .moved(let a, _, _), .copied(let a, _, _), .trashed(let a, _, _), .created(let a, _): return BrowserModel.canonicalPath(a)
        }
    }
}

/// Edit → Undo … / Redo … with ⌘Z and ⇧⌘Z, for the window's file actions.
/// While text is typed, ⌘Z and ⇧⌘Z are the text field's (the key monitor
/// hands them to it before the menu sees them).
struct UndoCommands: View {
    @ObservedObject var history: FileHistory
    @ObservedObject var window: WindowModel
    let model: BrowserModel

    var body: some View {
        let blocked = history.running || window.anySheetOpen
        Button(history.undoSteps.last.map { UndoMenuItems.undoTitle($0.kind) } ?? "Undo") { model.undo() }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(history.undoSteps.isEmpty || blocked)
        Button(history.redoSteps.last.map { UndoMenuItems.redoTitle($0.kind) } ?? "Redo") { model.redo() }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(history.redoSteps.isEmpty || blocked)
    }
}

/// "Undo …" / "Redo …" at the top of a context menu, when there is something.
struct UndoMenuItems: View {
    @ObservedObject var history: FileHistory
    let model: BrowserModel

    var body: some View {
        if let step = history.undoSteps.last {
            Button(Self.undoTitle(step.kind)) { model.undo() }.disabled(history.running)
        }
        if let step = history.redoSteps.last {
            Button(Self.redoTitle(step.kind)) { model.redo() }.disabled(history.running)
        }
        if !history.undoSteps.isEmpty || !history.redoSteps.isEmpty { Divider() }
    }

    static func undoTitle(_ kind: UndoStep.Kind) -> LocalizedStringKey {
        switch kind {
        case .rename: return "Undo Rename"
        case .trash: return "Undo Move to Trash"
        case .move: return "Undo Move"
        case .copy: return "Undo Copy"
        case .newFolder: return "Undo New Folder"
        }
    }

    static func redoTitle(_ kind: UndoStep.Kind) -> LocalizedStringKey {
        switch kind {
        case .rename: return "Redo Rename"
        case .trash: return "Redo Move to Trash"
        case .move: return "Redo Move"
        case .copy: return "Redo Copy"
        case .newFolder: return "Redo New Folder"
        }
    }
}
