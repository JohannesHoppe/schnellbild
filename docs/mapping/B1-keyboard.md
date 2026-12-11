# B1 Keyboard

What the app's keys follow: Apple's virtual key codes (the key monitor's `ContentView.keyInput`), Phiewer's default shortcuts (the preset "As in Phiewer", `ShortcutAction.keys(in:)`) and the keys the app takes from IINA and mpv (the Video menu's and the full view's video keys). The variants `schnellbild` and `phiewer` are the two presets of Settings → Keyboard; a key code row is the same for every preset and scope (`all`).

The preset "As in Phiewer" follows one rule for every action: Phiewer's own keys for it first (`Spec.phiewer`), then Schnellbild's own keys that Phiewer gives no other action where both work (overlapping `ShortcutScope`s). So ⌫, Phiewer's Delete, leaves Back in the grid and closing the full view, and stays with ending the slideshow, where the Trash doesn't work; L stays beside ⌥⌘L and S beside ⌥⌘S, keys Phiewer gives nothing. Phiewer's keys for features Schnellbild doesn't have are given to nothing.

## Sources

| Key | Document | Version | URL | Read |
|---|---|---|---|---|
| EVH | Apple, `Events.h` (HIToolbox, Carbon), the virtual key codes `kVK_*` | macOS SDK 27.2 (Xcode) | `MacOSX.sdk/System/Library/Frameworks/Carbon.framework/Versions/A/Frameworks/HIToolbox.framework/Versions/A/Headers/Events.h` | 2026-12-08 |
| IINA | IINA, `iina/config/iina-default-input.conf` (and mpv's defaults as IINA ships them, `iina/config/input.conf`) | `develop` at 344d222bae7dcdecf7bac95c792457215200f66d (2026-12-08) | `gh api repos/iina/iina/contents/iina/config/iina-default-input.conf?ref=344d222bae7dcdecf7bac95c792457215200f66d` | 2026-12-08 |
| MPVDOC | mpv, `DOCS/man/input.rst` (`cycle`) | afd386480c27e8556e9fdef503a9ca82ab754d4f | `gh api repos/mpv-player/mpv/contents/DOCS/man/input.rst?ref=afd386480c27e8556e9fdef503a9ca82ab754d4f` | 2026-12-08 |
| MPVCMD | mpv, `player/command.c` (`track_next`, `mp_property_switch_track`, the `sid` / `aid` properties and their aliases `sub` / `audio`) | afd386480c27e8556e9fdef503a9ca82ab754d4f | `gh api repos/mpv-player/mpv/contents/player/command.c?ref=afd386480c27e8556e9fdef503a9ca82ab754d4f` | 2026-12-08 |
| VLCK | VLCKit, `VLCMediaPlayer.h`: `currentAudioTrackIndex` "Pass -1 to disable." | 3.7.5 as built for the app (`Vendor/VLCKit.xcframework`) | `Scripts/fetch_vlckit.sh` | 2026-12-09 |
| PHS | Phiewer's default shortcuts: Johannes' screenshots of Phiewer's Settings → Shortcuts, every group, written out | November 2026 | `docs/phiewer-shortcuts.md` (repo) | 2026-12-08 |
| PHW | phiewer.com: home ("Delete bad shots with ⌫"), support ("Use arrow keys or swipe gestures to browse through your media."), the Pixea comparison ("⌫ moves the image to the Trash", "Exactly the same, with the arrow keys"), the Phiewer 8 post ("Arrow up and down jump one row up or down in every grid.") | as published | https://phiewer.com/, https://phiewer.com/support, https://phiewer.com/blog/pixea-alternative-mac, https://phiewer.com/blog/phiewer-8-update-showcases-drag-drop | 2026-12-08 |
| PHAS | Phiewer PRO, Mac App Store, version history: 6.5 (2026-06-02) "Images can now be opened and closed with the Space key in all gallery views (or assigned to a custom shortcut)"; 6 (2026-01-07) "New folder-based and gallery views: Exposé, Pinboard, and Grid"; 3.2.0 (2021-02-13) "Added CMD+R shortcut to refresh/reindex thumbs", "Added CMD+A shortcut to select all thumbs" | as published | https://apps.apple.com/us/app/id1270923434 | 2026-12-10 |
| PHRAW | phiewer.com, "RAW viewer for Mac" post: "Zoom in with ⌘+ and check whether the focus is spot on." | as published | https://phiewer.com/blog/raw-viewer-mac | 2026-12-10 |
| PHSORT | phiewer.com, "Sort photos into folders" post: "⌘Z undoes moving, copying and aliases, and replaced files come back too. ⇧⌘Z redoes it." | as published | https://phiewer.com/blog/sort-photos-into-folders-drag-drop-mac | 2026-12-10 |
| APPLE | Apple, "Mac keyboard shortcuts" | as published | https://support.apple.com/en-us/102650 | 2026-12-10 |

PHS is Phiewer's own list (its Settings → Shortcuts) and complete: a key it doesn't list is no default key of Phiewer's. phiewer.com publishes no list of its keys (its support page: "Press ⌘, to open settings. Under Keyboard Shortcuts you can view all available shortcuts and assign them as desired in the PRO version.").

## Mapping

| ID | Source says | Evidence | Code | Variants | Status |
|---|---|---|---|---|---|
| B1-01 | Delete (⌫) is key code 0x33 (51). | EVH: `kVK_Delete = 0x33` | `Schnellbild/ContentView.swift` `ContentView.keyInput` (`.backspace`) | all | matches |
| B1-02 | Escape is 0x35 (53). | EVH: `kVK_Escape = 0x35` | `ContentView.keyInput` (`.escape`) | all | matches |
| B1-03 | Return is 0x24 (36). | EVH: `kVK_Return = 0x24` | `ContentView.keyInput` (`.enter`) | all | matches |
| B1-04 | The keypad's Enter is 0x4C (76). | EVH: `kVK_ANSI_KeypadEnter = 0x4C` | `ContentView.keyInput` (`.enter`) | all | matches |
| B1-05 | Space is 0x31 (49). | EVH: `kVK_Space = 0x31` | `ContentView.keyInput` (`.space`) | all | matches |
| B1-06 | ← is 0x7B (123). | EVH: `kVK_LeftArrow = 0x7B` | `ContentView.keyInput` (`.left`) | all | matches |
| B1-07 | → is 0x7C (124). | EVH: `kVK_RightArrow = 0x7C` | `ContentView.keyInput` (`.right`) | all | matches |
| B1-08 | ↓ is 0x7D (125). | EVH: `kVK_DownArrow = 0x7D` | `ContentView.keyInput` (`.down`) | all | matches |
| B1-09 | ↑ is 0x7E (126). | EVH: `kVK_UpArrow = 0x7E` | `ContentView.keyInput` (`.up`) | all | matches |
| B1-10 | Home is 0x73 (115). | EVH: `kVK_Home = 0x73` | `ContentView.keyInput` (`.home`) | all | matches |
| B1-11 | End is 0x77 (119). | EVH: `kVK_End = 0x77` | `ContentView.keyInput` (`.end`) | all | matches |
| B1-12 | F1 is 0x7A (122). | EVH: `kVK_F1 = 0x7A` | `ContentView.keyInput` (`.f1`) | all | matches |
| B1-13 | F2 is 0x78 (120). | EVH: `kVK_F2 = 0x78` | `ContentView.keyInput` (`.f2`) | all | matches |
| B1-14 | F3 is 0x63 (99). | EVH: `kVK_F3 = 0x63` | `ContentView.keyInput` (`.f3`) | all | matches |
| B1-15 | F4 is 0x76 (118). | EVH: `kVK_F4 = 0x76` | `ContentView.keyInput` (`.f4`) | all | matches |
| B1-16 | F5 is 0x60 (96). | EVH: `kVK_F5 = 0x60` | `ContentView.keyInput` (`.f5`) | all | matches |
| B1-17 | F6 is 0x61 (97). | EVH: `kVK_F6 = 0x61` | `ContentView.keyInput` (`.f6`) | all | matches |
| B1-18 | F7 is 0x62 (98). | EVH: `kVK_F7 = 0x62` | `ContentView.keyInput` (`.f7`) | all | matches |
| B1-19 | F8 is 0x64 (100). | EVH: `kVK_F8 = 0x64` | `ContentView.keyInput` (`.f8`) | all | matches |
| B1-20 | F9 is 0x65 (101). | EVH: `kVK_F9 = 0x65` | `ContentView.keyInput` (`.f9`) | all | matches |
| B1-21 | F10 is 0x6D (109). | EVH: `kVK_F10 = 0x6D` | `ContentView.keyInput` (`.f10`) | all | matches |
| B1-22 | Help is 0x72 (114), where full PC keyboards have Insert. | EVH: `kVK_Help = 0x72` | `ContentView.keyInput` (`.insert`) | all | matches |
| B1-23 | Tab is 0x30 (48). | EVH: `kVK_Tab = 0x30` | `ContentView.keyInput` (`.tab`) | all | matches |
| B1-24 | Page Up is 0x74 (116), Page Down 0x79 (121); the app has no action for them, so they are neither read as a key nor taken as keys that move the selection. | EVH: `kVK_PageUp = 0x74`, `kVK_PageDown = 0x79` | `ContentView.keyInput` (nil); `ContentView.movesSelection` | all | fixed |
| B1-25 | Forward Delete (⌦) is 0x75 (117); the app has no action for it. | EVH: `kVK_ForwardDelete = 0x75` | `ContentView.keyInput` (nil); `ContentView.movesSelection` | all | fixed |
| B1-26 | A, S, C and M are 0x00, 0x01, 0x08, 0x2E; a letter key is read as the character it types. | EVH: `kVK_ANSI_A = 0x00`, `kVK_ANSI_S = 0x01`, `kVK_ANSI_C = 0x08`, `kVK_ANSI_M = 0x2E` | `ContentView.keyInput` (`.char`) | all | matches |
| B1-27 | CLAUDE.md's list of key codes (51, 53, 36/76, 49, 123 to 126, 115, 119, 122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 114, 48) is Events.h's for those keys; Home, End and the arrows move the selection. | EVH, as B1-01 to B1-23 | `ContentView.keyInput`; `ContentView.movesSelection` | all | matches |
| B1-28 | → and ← are Next and Previous (in the large view: the next and previous item). | PHS "Next → / Previous ←"; PHW support "Use arrow keys … to browse through your media"; Pixea comparison "Exactly the same, with the arrow keys" | `Schnellbild/Shortcuts.swift` `ShortcutAction.fullNextItem`, `.fullPreviousItem`, `keys(in:)` | schnellbild, phiewer | matches |
| B1-29 | → and ← step through the grid. | as B1-28 | `ShortcutAction.gridNext`, `.gridPrevious` | schnellbild, phiewer | matches |
| B1-30 | ↑ and ↓ jump a row in every grid. | PHW Phiewer 8 post: "Arrow up and down jump one row up or down in every grid." | `ShortcutAction.gridRowUp`, `.gridRowDown` | schnellbild, phiewer | matches |
| B1-31 | ⌘→ and ⌘← seek forward and back in a video. | PHS "Video Seek Forward ⌘→ / Video Seek Backward ⌘←" | `ShortcutAction.fullNext`, `.fullPrevious` | schnellbild, phiewer | matches |
| B1-32 | Space starts and stops a video. | PHS "Start/Stop Video Space" | `ShortcutAction.fullSpace`, `.showPause` | schnellbild, phiewer | matches |
| B1-33 | Space opens and closes pictures in Phiewer's gallery views, Grid among them. | PHAS 6.5 "opened and closed with the Space key in all gallery views"; 6 "gallery views: Exposé, Pinboard, and Grid" | `ShortcutAction.gridOpen` | schnellbild, phiewer | matches |
| B1-34 | ⌘+ and ⌘- zoom in and out. | PHRAW "Zoom in with ⌘+ and check whether the focus is spot on."; ⌘- from PHS "Zoom In ⌘+ / Zoom Out ⌘-" only (no published source) | `ShortcutAction.zoomIn`, `.zoomOut`, `.largerThumbnails`, `.smallerThumbnails` | schnellbild, phiewer | matches |
| B1-35 | ⌫ moves the item to the Trash. | PHS "Delete ⌫"; PHW home "Delete bad shots with ⌫"; Pixea comparison "⌫ moves the image to the Trash" | `ShortcutAction.trash`; `Shortcuts.resolve` | schnellbild, phiewer | matches |
| B1-36 | ⌫ being Delete, Back in the grid has no key of its own in the preset. | as B1-35 | `ShortcutAction.gridBack`, `keys(in:)` | schnellbild, phiewer | matches |
| B1-37 | ⌫ being Delete, closing the full view keeps Esc and ↩ only. | as B1-35 | `ShortcutAction.closeFullView`, `keys(in:)` | schnellbild, phiewer | matches |
| B1-38 | ⌫ is Phiewer's Delete everywhere; the Trash doesn't work in Schnellbild's slideshow, so ⌫ keeps ending it. | PHS: ⌫ is Delete (group Edit), its Slideshow group has no ⌫ | `ShortcutAction.endSlideshow`, `keys(in:)`; `Shortcuts.resolve` | schnellbild, phiewer | kept: the Trash doesn't work in the slideshow, so ⌫ (Phiewer's Delete, PHS group Edit) keeps ending it, by the preset's rule |
| B1-39 | ⌘R renames (the grid). | PHS "Rename ⌘R"; PHAS 3.2.0 (2021, the app before its version 6 rewrite) "Added CMD+R shortcut to refresh/reindex thumbs", which PHS, the current list, doesn't show | `ShortcutAction.gridRename` | schnellbild, phiewer | matches |
| B1-40 | ⌘R renames (the large view). | PHS "Rename ⌘R" | `ShortcutAction.fullRename` | schnellbild, phiewer | matches |
| B1-41 | ⌘R being Rename, Reload has no key in the preset. | PHS "Rename ⌘R" | `ShortcutAction.reload`, `keys(in:)` | schnellbild, phiewer | matches |
| B1-42 | ⌥⌘L switches between the folder and thumbnail views; L, which Phiewer gives nothing, stays. | PHS "Switch folder/thumbnail view ⌥⌘L" | `ShortcutAction.toggleList`, `keys(in:)` | schnellbild, phiewer | fixed |
| B1-43 | ⌥⌘S starts the slideshow; S, which Phiewer gives nothing, stays. | PHS "Slideshow Start/Stop ⌥⌘S" | `ShortcutAction.startSlideshow`, `keys(in:)` | schnellbild, phiewer | fixed |
| B1-44 | ⌥⌘S stops the slideshow (Stop Slideshow has no key of its own); Schnellbild's Esc, S, ↩ and ⌫ stay. | PHS "Slideshow Start/Stop ⌥⌘S", "Stop Slideshow: none by default" | `ShortcutAction.endSlideshow`, `keys(in:)` | schnellbild, phiewer | fixed |
| B1-45 | ⇧⌘N makes a new folder. | PHS "New Folder ⇧⌘N" | `ShortcutAction.newFolder` | schnellbild, phiewer | matches |
| B1-46 | ⌘A selects all. | PHS "Select All ⌘A"; PHAS 3.2.0 "Added CMD+A shortcut to select all thumbs"; APPLE "Command-A: Select All items." | `ShortcutAction.markAll` | schnellbild, phiewer | matches |
| B1-47 | ⌘F searches. | PHS "Search ⌘F" | `ShortcutAction.search` | schnellbild, phiewer | matches |
| B1-48 | ⌘O opens. | PHS "Open … ⌘O" | `ShortcutAction.openFolder` | schnellbild, phiewer | matches |
| B1-49 | ⇧⌘R shows the item in the Finder. | PHS "Show in Finder ⇧⌘R" | `ShortcutAction.reveal` | schnellbild, phiewer | matches |
| B1-50 | ⌃⌘2 shows and hides the Get Info sidebar (Schnellbild's Inspector); I and ⌘I stay. | PHS "Sidebar Expand/Collapse Get Info ⌃⌘2" | `ShortcutAction.info`, `keys(in:)`; `Shortcuts.resolve` | schnellbild, phiewer | fixed |
| B1-51 | ⌘Z, ⇧⌘Z, ⌘C and ⌘V are Undo, Redo, Copy and Paste: the system's, no action's. | PHS "Undo ⌘Z", "Redo ⇧⌘Z", "Copy ⌘C", "Paste ⌘V"; PHSORT "⌘Z undoes moving, copying and aliases, and replaced files come back too. ⇧⌘Z redoes it."; APPLE "Command-C: Copy the selected item to the Clipboard. This also works for files in the Finder.", "Command-V: Paste the contents of the Clipboard into the current document or app. This also works for files in the Finder.", "Command-Z: Undo the previous command. You can then press Shift-Command-Z to Redo, reversing the undo command." | `Shortcuts.isReserved` | schnellbild, phiewer | matches |
| B1-52 | ⌘D duplicates; Schnellbild has no Duplicate, ⌘D stays its bookmark. | PHS "Duplicate ⌘D" | `ShortcutAction.bookmark` | schnellbild, phiewer | kept: Schnellbild has no Duplicate; ⌘D stays its bookmark, by the preset's rule |
| B1-53 | ⌘1 to ⌘3 switch the gallery views; Schnellbild has none, ⌘1 to ⌘6 stay its sorting. | PHS "Exposé On/Off ⌘1", "Pinboard On/Off ⌘2", "Grid On/off ⌘3" | `ShortcutAction.sorts` | schnellbild, phiewer | kept: Schnellbild has no gallery views; ⌘1 to ⌘6 stay its sorting, by the preset's rule |
| B1-54 | Phiewer's keys for features Schnellbild doesn't have (Loop Video ⌘L, Autoplay ⇧⌘P, Crossfade ⌥⌘X, Toolbar ⌃⌘T, To Start Screen ⌘0, Print ⌘P, Share ⇧⌘S, the other sidebars ⌃⌘1 / ⌃⌘3 …) belong to no action. | PHS, groups Control, Display, File, Gallery | `ShortcutAction.keys(in:)` | schnellbild, phiewer | kept: no such feature in Schnellbild, so its key goes to nothing, by the preset's rule |
| B1-55 | Phiewer has no tour, playlist or fine skim keys: those keep Schnellbild's. | PHS (none listed) | `ShortcutAction.tourPrevious`, `.tourNext`, `.listUp`, `.listDown`, `.listShow`, `.listTakeOut`, `.fullFineBack`, `.fullFineAhead` | schnellbild, phiewer | matches |
| B1-56 | V shows and hides the subtitles. | IINA `iina-default-input.conf`: `v cycle sub-visibility # hide or show the subtitles` (under "# Alternative mpv key bindings"); mpv's `input.conf` the same | `ShortcutAction.subtitles`; `BrowserModel.handleCharacter` | schnellbild, phiewer | matches |
| B1-57 | IINA binds no ⇧V (mpv's own ⇧V is another command); ⇧V is V. | IINA `iina-default-input.conf` (no `V` / `Shift+v`); mpv `input.conf`: `V cycle sub-ass-vsfilter-aspect-compat` | `Shortcuts.shiftIgnored`, `Shortcuts.resolve` | schnellbild, phiewer | matches |
| B1-58 | ⌃⌘S cycles the subtitle track. | IINA: `Ctrl+Meta+s cycle sub` | `ShortcutAction.nextSubtitle` | schnellbild, phiewer | matches |
| B1-59 | `cycle sub` goes to the next track, after the last to none, after none to the first. | MPVCMD `track_next` (from the last track `next` stays NULL; from none `seen` is true and the first unselected track is next), `mp_property_switch_track` (`M_PROPERTY_SWITCH`), `M_PROPERTY_ALIAS("sub", "sid")`; MPVDOC `cycle` | `Schnellbild/VideoTracks.swift` `VideoTracks.nextSubtitle`; `BrowserModel.nextSubtitleTrack` | schnellbild, phiewer | matches |
| B1-60 | ⌃⌘A cycles the audio track: the next, after the last none (no sound), after none the first; a video with one track turns its sound off and on. | IINA: `Ctrl+Meta+a cycle audio`; MPVCMD `track_next` and `mp_property_switch_track` as B1-59, `{"aid", mp_property_switch_track, …}`, `M_PROPERTY_ALIAS("audio", "aid")`; VLCK `currentAudioTrackIndex` "Pass -1 to disable." | `ShortcutAction.nextAudio`; `VideoTracks.nextAudio`, `VideoTracks.noAudio`; `BrowserModel.nextAudioTrack`, `selectAudio`; `AVPlaybackControl.selectAudioTrack` | schnellbild, phiewer | fixed |
| B1-61 | ⌘\ sets normal speed. | IINA: `Meta+\ set speed 1.0` | `ShortcutAction.normalSpeed` | schnellbild, phiewer | matches |
| B1-62 | IINA's ⌘[ ⌘] change the speed; here they are Back and Forward, as the code's comments say. | IINA: `Meta+[ multiply speed 0.5`, `Meta+] multiply speed 2.0` | `ShortcutAction.back`, `.forward`; comment in `BrowserModel.handleCharacter` | schnellbild, phiewer | matches |
| B1-63 | Slower and faster are not claimed as IINA's (< and >, IINA binds `Shift+Meta+<` / `>` to chapters and `Alt+Meta+[` / `]` to speed). | IINA `iina-default-input.conf` | `ShortcutAction.slower`, `.faster` | schnellbild, phiewer | matches |
