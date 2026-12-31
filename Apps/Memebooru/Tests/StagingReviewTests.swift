import Foundation
import Testing
import SwiftUI
import MemebooruCore
@testable import Memebooru

@Test @MainActor func galleryGridFitsPageAtAllZoomLevels() {
    for width: CGFloat in [320, 370, 390, 750, 751, 850, 851, 980, 1210, 1211, 1280, 1440, 1650, 1920] {
        let layout = ArchiveLayout(width: width)
        let page = width - (layout.drawer ? 0 : layout.sidebar)
        let available = page - 2 * layout.gutter
        for zoom in Theme.zoomSteps {
            let (n, box) = layout.grid(pageWidth: page, zoom: zoom)
            let used = CGFloat(n) * box.width + CGFloat(n - 1) * layout.columnGap
            #expect(n >= 1 && box.width > 0)
            #expect(used <= available && available - used < CGFloat(n))
            #expect(box.height == layout.tileHeight * zoom)
            #expect(layout.detailWidth(zoom: zoom) + 2 * layout.detailInset <= available)
            #expect(layout.detailInset + layout.gutter >= Space.m + Space.xs)
        }
        let columns = layout.grid(pageWidth: page, zoom: 1).columns
        if width <= 390 { #expect(columns == 2) }
        if width == 1440 { #expect(columns == 6) }
    }
}

/// The app's model driven the way the screens drive it — on a throwaway collection, never the real one.
@MainActor
final class AppFixture {
    let dir: URL
    let library = Library()
    private let savedDefaults: [String: Any?]
    private static let keys = ["stagingKind", "stagingFilter", "stagingGrid", "collectionPath", "waybackEnabled"]

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mb-app-\(UUID().uuidString)/Test.memebooru")
        let d = AppDefaults.store
        savedDefaults = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0, d.object(forKey: $0)) })
        library.waybackEnabled = false                     // never talk to archive.org from a test
        library.open(dir, remember: false)                 // never becomes the collection the app opens next
        library.stagingKind = nil
        library.stagingFilter = ""
        library.stagingGrid = true
    }

    func tearDown() {
        library.go(.gallery)
        let d = AppDefaults.store
        for (k, v) in savedDefaults { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    var staging: StagingArea { library.staging! }
    var collection: MemebooruCore.Collection { library.collection! }

    @discardableResult
    func text(_ s: String) throws -> StagedItem { try staging.add(text: s, source: "test") }

    @discardableResult
    func tweet(_ id: String, handle: String, text: String?, sizes: [TweetPayload.MediaSize]? = nil,
               media: Int = 0, replyTo: String? = nil) throws -> StagedItem {
        let json = dir.deletingLastPathComponent().appendingPathComponent("tweet-\(id).json")
        try Data("{}".utf8).write(to: json)
        var p = TweetPayload(tweetID: id, url: "https://x.com/\(handle)/status/\(id)", authorName: handle.capitalized, handle: handle,
                             replyToTweetID: replyTo)
        p.mediaSizes = sizes
        var extras: [StagedExtra] = []
        for i in 0..<media {
            let f = dir.deletingLastPathComponent().appendingPathComponent("m\(id)-\(i).png")
            try Self.png(width: 40, height: 20).write(to: f)
            extras.append(StagedExtra(role: .media, order: i, url: f))
        }
        return try staging.add(file: json, source: "x:\(handle)", originalName: "tweet-\(id).json", kind: .tweet,
                               textVerbatim: text, payload: .tweet(p), extraTags: ["@\(handle)"], extras: extras)
    }

    func picture(_ name: String, width: Int = 64, height: Int = 32) throws -> StagedItem {
        let f = dir.deletingLastPathComponent().appendingPathComponent(name)
        try Self.png(width: width, height: height).write(to: f)
        return try staging.add(file: f, source: "folder")
    }

    /// A real PNG (the analyser and the thumbnailer open it).
    static func png(width: Int, height: Int, orientation: Int? = nil) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.3, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, (orientation == nil ? "public.png" : "public.jpeg") as CFString, 1, nil)!
        let props: [CFString: Any] = orientation.map { [kCGImagePropertyOrientation: $0] } ?? [:]
        CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    /// Waits (briefly) for background work the screens kick off.
    func eventually(_ what: String, timeout: Double = 15, _ check: () throws -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if try check() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("timed out waiting for \(what)")
    }
}

@MainActor
@Suite(.serialized) struct StagingReviewTests {
    @Test func invalidInputOrFailedStorageNeverPretendsToAddAMeme() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library
        l.go(.history)
        #expect(throws: CollectionError.self) { try l.stage(text: "  \t\n") }
        await #expect(throws: CollectionError.self) { try await l.importTweet("not a tweet") }
        #expect(!l.stage(urls: []))
        #expect(!l.stage(urls: [URL(string: "https://example.invalid/local.png")!]))
        try f.collection.db.exec("""
            CREATE TEMP TRIGGER fail_insert BEFORE INSERT ON staged
            BEGIN SELECT RAISE(ABORT, 'no room'); END
            """)
        #expect(throws: (any Error).self) { try l.stage(text: "do not lose this") }
        #expect(l.busy == nil && l.section == .history)
        #expect(try f.staging.count() == 0)
    }

    @Test func addingTextWhileDraftHasInvalidTagsKeepsBothInputs() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, draft = try f.text("original")
        l.go(.staging)
        l.openStaged = draft.id
        let editor = try #require(l.stagingEditor)
        editor.general = "-invalid"
        try l.stage(text: "new")
        #expect(l.openStaged == draft.id && l.stagingEditor === editor)
        #expect(l.errorMessage != nil && editor.general == "-invalid")
        #expect(try f.staging.count() == 2)
        editor.general = "valid"
        #expect(l.go(.staging))
        #expect(try f.staging.get(draft.id)?.userTags == ["valid"])
    }

    @Test func pickerErrorsAreVisibleButCancellationIsQuiet() {
        let l = Library(), url = FileManager.default.temporaryDirectory
        #expect(l.pickerSelection(.success(url)) == url)
        #expect(l.pickerSelection(Result<URL, Error>.failure(CocoaError(.userCancelled))) == nil)
        #expect(l.errorMessage == nil)
        let denied = CocoaError(.fileReadNoPermission)
        #expect(l.pickerSelection(Result<[URL], Error>.failure(denied)) == nil)
        #expect(l.errorMessage == denied.localizedDescription)
    }

    @Test func closedCollectionRefusesAnImport() throws {
        let l = Library()
        #expect(throws: CollectionError.self) { try l.stage(text: "keep me") }
        #expect(!l.stage(urls: [FileManager.default.temporaryDirectory]))
        #expect(l.errorMessage != nil && l.busy == nil)
    }

    @Test func addingTextRevealsTheNewDraftWithoutLosingPostEdits() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, post = Meme(kind: .text)
        try f.collection.memes.insert(post)
        l.stagingKind = .image
        l.stagingFilter = "elsewhere"
        l.openDetail(post.id)
        l.detailStack.last?.context = "keep this edit"
        try l.stage(text: "  the new draft\n")
        #expect(l.section == .staging)
        #expect(l.detailStack.isEmpty)
        #expect(try f.collection.memes.get(post.id)?.context == "keep this edit")
        #expect(l.shownStaged.map(\.textVerbatim) == ["  the new draft\n"])
        #expect(try f.collection.memes.count() == 1)
    }

    @Test func failedImportStaysOnTheCurrentPage() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library
        l.go(.tags)
        let missing = f.dir.deletingLastPathComponent().appendingPathComponent("missing.jpg")
        l.stage(urls: [missing])
        try await f.eventually("missing file") { l.busy == nil }
        #expect(l.section == .tags)
        #expect(l.errorMessage?.contains("missing.jpg") == true)
        #expect(l.stagedItems.isEmpty)
    }

    @Test func importingPicturesRespectsMatchingFiltersAndReportsSkippedFiles() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library
        let file = f.dir.deletingLastPathComponent().appendingPathComponent("sunset.png")
        try AppFixture.png(width: 20, height: 24).write(to: file)
        l.stagingKind = .image
        l.stagingFilter = "sunset"
        l.stage(urls: [file, file.deletingLastPathComponent().appendingPathComponent("broken.jpg")])
        try await f.eventually("partial import") { l.busy == nil }
        #expect(l.section == .staging)
        #expect(l.shownStaged.map(\.originalName) == ["sunset.png"])
        #expect(l.stagingKind == .image && l.stagingFilter == "sunset")
        #expect(l.errorMessage?.contains("broken.jpg") == true)
        #expect(l.errorMessage?.contains(f.dir.path) == false)
    }

    @Test func staleStopAndOverlappingDropsCannotReplaceTheActiveOperation() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library
        l.cancelActiveImport()
        #expect(l.busy == nil)
        l.busy = "Exporting…"
        let file = f.dir.deletingLastPathComponent().appendingPathComponent("picture.png")
        try AppFixture.png(width: 20, height: 24).write(to: file)
        l.stage(urls: [file])
        #expect(l.busy == "Exporting…")
        if l.busy != "Exporting…" { try await f.eventually("overlap") { l.busy == nil } }
        #expect(try f.staging.count() == 0)
    }

    @Test func anInvalidDraftBlocksCommitBeforeAdvancing() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try f.text("before")
        _ = try f.text("another")
        let l = f.library
        l.go(.staging)
        l.openStaged = item.id
        let editor = try #require(l.stagingEditor)
        editor.general = "-invalid"
        l.commitAndAdvance(item)
        try await f.eventually("commit settled") { l.canUndo }
        #expect(l.openStaged == item.id && l.stagingEditor === editor)
        #expect(l.errorMessage != nil)
        #expect(try f.collection.memes.count() == 0)
        #expect(try f.staging.count() == 2)
    }

    @Test func saveChangesKeepsTheDraftAndThePostAboveItOpen() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try f.text("draft"), post = Meme(kind: .text)
        try f.collection.memes.insert(post)
        let l = f.library
        l.go(.staging)
        l.openStaged = item.id
        let draft = try #require(l.stagingEditor)
        #expect(!l.hasPendingChanges)
        draft.context = "draft note"
        #expect(l.hasPendingChanges)
        l.openDetail(post.id)
        let page = try #require(l.detailStack.last)
        page.editingTags = true
        page.general = "sunset"
        page.context = "post note"
        #expect(l.savePendingChanges())
        #expect(!l.hasPendingChanges && page.editingTags)
        #expect(l.stagingEditor === draft && l.detailStack.last === page)
        #expect(try f.staging.get(item.id)?.context == "draft note")
        #expect(try f.collection.memes.get(post.id)?.context == "post note")
        #expect(l.tags(of: post.id).map(\.name) == ["sunset"])
        draft.meta = "-invalid"
        page.verbatim = "second edit"
        #expect(!l.savePendingChanges())
        #expect(l.hasPendingChanges && draft.meta == "-invalid")
        #expect(try f.collection.memes.get(post.id)?.textVerbatim == "second edit")
        draft.revert()
        #expect(!l.hasPendingChanges && draft.context == "draft note")
        #expect(l.savePendingChanges())
    }

    @Test func savingAListRowKeepsEditingAndRevertUsesTheLastSave() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try f.text("text")
        let l = f.library
        l.go(.staging)
        l.stagingGrid = false
        l.toggleStagedRow(item)
        let draft = try #require(l.stagingEditor)
        draft.general = "Cat cat"
        draft.context = "first"
        #expect(l.savePendingChanges())
        #expect(l.stagingEditor === draft && !l.hasPendingChanges)
        #expect(try f.staging.get(item.id)?.userTags == ["cat"])
        draft.verbatim = "new text"
        draft.general = "-invalid"
        #expect(!l.savePendingChanges())
        #expect(draft.changed && l.errorMessage != nil)
        draft.revert()
        #expect(!draft.changed && draft.general == "cat")
        #expect(draft.context == "first" && draft.verbatim != "new text")
        #expect(try f.collection.memes.count() == 0)
    }

    #if os(macOS)
    @Test func editingShortcutsGoToTheActiveTextView() {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 220, height: 100))
        text.string = "draft\nkeep these notes"
        text.setSelectedRange(NSRange(location: 12, length: 0))
        #expect(StagedDetailView.handleTextShortcut(.leftArrow, responder: text))
        #expect(text.selectedRange().location == 6)
        #expect(StagedDetailView.handleTextShortcut(.rightArrow, responder: text))
        #expect(text.selectedRange().location == text.string.utf16.count)
        #expect(StagedDetailView.handleTextShortcut(.delete, responder: text))
        #expect(text.string == "draft\n")
        #expect(!StagedDetailView.handleTextShortcut(.delete, responder: nil))
    }

    @Test func quittingRequiresEveryEditorToSave() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try f.text("staged"), post = Meme(kind: .text)
        try f.collection.memes.insert(post)
        let l = f.library
        let delegate = AppDelegate()
        delegate.library = l
        l.go(.staging)
        l.openStaged = item.id
        l.stagingEditor?.context = "keep draft"
        l.openDetail(post.id)
        let page = try #require(l.detailStack.last)
        page.context = "typed"
        page.general = "-invalid"
        #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
        #expect(page.changed && page.context == "typed")
        #expect(try f.collection.memes.get(post.id)?.context == nil)
        #expect(try f.staging.get(item.id)?.context == "keep draft")
        page.general = "fixed"
        #expect(delegate.applicationShouldTerminate(.shared) == .terminateNow)
        #expect(try f.collection.memes.get(post.id)?.context == "typed")
        #expect(!l.hasPendingChanges)
    }
    #endif

    @Test func undoDiscardRestoresTheLastEditsFromBothDraftEditors() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, a = try f.text("a"), b = try f.text("b")
        l.go(.staging)
        l.openStaged = a.id
        l.stagingEditor?.general = "bird sky"
        l.stagingEditor?.context = "before discard"
        l.discardAndAdvance(a)
        #expect(l.openStaged == b.id)
        l.undoLast()
        #expect(try f.staging.get(a.id)?.userTags == ["bird", "sky"])
        #expect(try f.staging.get(a.id)?.context == "before discard")
        l.popDetailImmediate()
        l.toggleStagedRow(b)
        l.stagingEditor?.general = "-invalid"
        l.discard(b)
        #expect(l.errorMessage != nil && l.stagingEditor?.general == "-invalid")
        #expect(try f.staging.get(b.id) != nil)
        l.errorMessage = nil
        l.stagingEditor?.general = "dog"
        l.discard(b)
        l.undoLast()
        #expect(try f.staging.get(b.id)?.userTags == ["dog"])
    }

    @Test func makingAnotherPictureKeepsOpenDraftEdits() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.picture("one.png"), b = try f.picture("two.png"), draft = try f.text("third")
        let l = f.library
        l.go(.staging)
        l.openStaged = draft.id
        l.stagingEditor?.context = "unsaved"
        l.applyComposite(.new([a.id, b.id]), layout: CompositeLayout(.column), order: [0, 1])
        try await f.eventually("new picture") { l.busy == nil }
        #expect(l.openStaged != nil && l.openStaged != draft.id)
        #expect(try f.staging.get(draft.id)?.context == "unsaved")
    }

    @Test func undoTaggingSavesOpenNotesAndRefreshesTheEditor() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("first"), b = try f.text("second")
        let l = f.library
        l.go(.staging)
        l.stagingSelecting = true
        l.selectShown()
        #expect(await l.addTagsToSelection("cat dog"))
        #expect(l.lastUndoLabel == "Added tags to 2 drafts" && l.notice == nil)
        let batch = try #require(l.undoBatches.first)
        #expect(await l.addTagsToSelection("DOG"))
        #expect(l.undoBatches == [batch] && l.notice != nil)
        l.stagingSelecting = false
        l.openStaged = a.id
        l.stagingEditor?.general = "cat dog later"
        l.stagingEditor?.context = "keep this"
        l.busy = "Saving…"
        l.undoLast()
        #expect(try f.staging.get(b.id)?.userTags == ["cat", "dog"])
        l.busy = nil
        l.undoLast()
        #expect(l.lastUndoLabel == nil && l.undoBatches.first?.undone == true)
        #expect(l.stagingEditor?.general == "later" && l.stagingEditor?.context == "keep this")
        l.popDetailImmediate()
        #expect(try f.staging.get(a.id)?.userTags == ["later"])
        #expect(try f.staging.get(a.id)?.context == "keep this")
        #expect(try f.staging.get(b.id) == b)
    }

    @Test func undoStripCanOnlyUndoTheOperationItShows() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("one"), b = try f.text("two")
        let l = f.library
        l.go(.staging)
        l.stagingSelecting = true
        l.toggleSelected(a)
        #expect(await l.addTagsToSelection("first"))
        try f.staging.addTags(["second"], to: [b.id])
        l.go(.history)
        l.undoLast()
        #expect(try f.staging.get(a.id) == a)
        #expect(try f.staging.get(b.id)?.userTags == ["second"])
        #expect(l.undoBatches.map(\.undone) == [false, true])
        l.undoLast()
        #expect(try f.staging.get(b.id)?.userTags == ["second"])
    }

    @Test func discardingLastDraftLeavesSelectionMode() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("only")
        let l = f.library
        l.go(.staging)
        l.stagingSelecting = true
        l.discard(a)
        #expect(l.stagedItems.isEmpty && !l.stagingSelecting)
    }

    @Test func historyShowsIndividualChangesAndClosesWhenRemovedManually() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        var a = try f.text("already tagged")
        a.userTags = ["cat"]
        try f.staging.update(a)
        let b = try f.text("new")
        let l = f.library
        l.go(.staging)
        l.stagingSelecting = true
        l.selectShown()
        #expect(await l.addTagsToSelection("cat dog"))
        let batch = try #require(l.undoBatches.first)
        let entries = l.undoEntries(of: batch.id)
        #expect(entries.first(where: { $0.draft?.id == a.id })?.tags == ["dog"])
        let second = try #require(entries.first(where: { $0.draft?.id == b.id }))
        #expect(second.tags == ["cat", "dog"])
        l.restoreUndoEntry(second.id)
        #expect(l.undoEntries(of: batch.id).first(where: { $0.id == second.id })?.entry.undone == true)
        l.openStaged = a.id
        l.stagingEditor?.general = "cat"
        l.popDetailImmediate()
        #expect(l.undoBatches.first?.undone == true)
        #expect(try f.staging.get(a.id) == a)
        #expect(try f.staging.get(b.id) == b)
    }

    @Test func selectAllKeepsOrderAndTaggingIsLimitedToTheseDrafts() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("apple"), b = try f.text("apple tree"), hidden = try f.text("pear")
        let l = f.library
        l.reloadStaging()
        l.stagingFilter = "apple"
        l.stagingSelecting = true
        l.toggleSelected(b)
        l.selectShown()
        l.selectShown()
        #expect(l.stagingSelection == [b.id, a.id])
        #expect(await !l.addTagsToSelection("new -bad"))
        #expect(l.errorMessage != nil && l.busy == nil)
        l.errorMessage = nil
        #expect(await l.addTagsToSelection("Fall\tFALL\nFruit"))
        #expect(l.selectedStaged.map(\.userTags) == [["fall", "fruit"], ["fall", "fruit"]])
        #expect(try f.staging.get(hidden.id) == hidden)
        l.stagingFilter = "FRUIT\tTrEe"
        #expect(l.shownStaged.map(\.id) == [b.id])
        #expect(l.stagingSelection == [b.id])
        #expect(try f.collection.memes.count() == 0)
    }

    @Test func listAndDetailEditsSurviveNavigationAndInvalidTagsKeepTheEditorOpen() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("draft"), b = try f.text("two")
        let l = f.library
        l.go(.staging)
        l.toggleStagedRow(a)
        l.stagingEditor?.general = "Cat\tcat\nbird"
        l.stagingEditor?.context = "notes"
        l.toggleStagedRow(b)
        let edited = try #require(try f.staging.get(a.id))
        #expect(edited.context == "notes" && edited.userTags == ["cat", "bird"])
        #expect(l.stagingEditor?.id == b.id)
        l.stagingEditor?.general = "-oops"
        l.go(.gallery)
        #expect(l.stagingEditor?.general == "-oops" && l.section == .staging)
        #expect(try f.staging.get(b.id) == b)
        l.stagingEditor?.general = "ok"
        l.toggleStagedRow(b)
        #expect(l.stagingEditor == nil)
        l.openStaged = a.id
        l.stagingEditor?.verbatim = "edited by swipe"
        l.popDetailImmediate()
        #expect(l.openStaged == nil)
        #expect(try f.staging.get(a.id)?.textVerbatim == "edited by swipe")
        l.openStaged = b.id
        l.stagingEditor?.context = "saved by search"
        l.typedQuery = "cat"
        #expect(try f.staging.get(b.id)?.context == "saved by search")
        #expect(l.section == .gallery && l.stagingEditor == nil)
    }

    @Test func savingNotesPreservesNewerDraftFieldsAndAllowsFurtherEdits() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try f.text("original")
        let l = f.library
        l.go(.staging)
        l.openStaged = item.id
        l.stagingEditor?.context = "new note"
        var updated = item
        updated.textExact = "updated elsewhere"
        updated.userTags = ["extra"]
        try f.staging.update(updated)
        let saved = try #require(l.saveStagedEditor(item))
        #expect(saved.userTags == ["extra"] && saved.textExact == "updated elsewhere")
        #expect(saved.context == "new note")
        #expect(l.stagingEditor?.general == "extra")
        l.stagingEditor?.context = ""
        l.go(.gallery)
        #expect(try f.staging.get(item.id) == updated)
    }

    @Test func failedCollectionSwitchKeepsTheDraftOpen() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try f.text("stay")
        let l = f.library
        l.go(.staging)
        l.openStaged = item.id
        l.stagingEditor?.general = "safe"
        let file = f.dir.appendingPathComponent("file")
        try Data().write(to: file)
        l.open(file, remember: false)
        #expect(l.errorMessage != nil)
        #expect(l.openStaged == item.id && l.stagingEditor?.general == "safe")
    }

    @Test func restoringFromHistoryClearsTheOldUndoButton() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("first"), b = try f.text("second")
        let l = f.library
        l.reloadStaging()
        l.discard(a)
        l.discard(b)
        let batch = try #require(l.undoBatches.first)
        l.restoreUndoBatch(batch.id)
        #expect(l.lastUndoLabel == nil && l.stagedItems == [b])
        #expect(l.undoBatches.filter { !$0.undone }.count == 1)
    }

    @Test func failingToRecordUndoKeepsTheEditorAndSelection() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("first")
        let l = f.library
        l.reloadStaging()
        l.stagingSelecting = true
        l.selectShown()
        try f.collection.db.exec("""
            CREATE TEMP TRIGGER no_trash BEFORE INSERT ON undo_entry
            BEGIN SELECT RAISE(FAIL, 'rollback'); END
            """)
        l.discardSelected()
        #expect(l.selectedStaged == [a] && l.stagingSelecting && l.lastUndoLabel == nil)
        let meme = Meme(kind: .text)
        try f.collection.memes.insert(meme)
        #expect(!l.delete(meme.id))
        #expect(try f.collection.memes.count() == 1)
    }

    @Test func discardIsLimitedToMatchesAndUndoRestoresOnlyThose() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("sea one"), b = try f.text("cloud"), c = try f.text("sea two")
        let other = try f.tweet("7", handle: "sea", text: "water")
        let l = f.library
        l.reloadStaging()
        l.stagingKind = .text
        l.stagingFilter = "missing"
        l.discardAllStaged()
        #expect(l.stagedItems.count == 4 && l.lastUndoLabel == nil)
        l.stagingFilter = "sea"
        l.discardAllStaged()
        #expect(Set(l.stagedItems.map(\.id)) == [b.id, other.id])
        #expect(l.undoBatches.first?.count == 2)
        l.undoLast()
        #expect(Set(l.shownStaged.map(\.id)) == [a.id, c.id])
    }

    @Test func changingFiltersDropsHiddenSelectionsWithoutReordering() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.picture("red-one.png"), b = try f.picture("blue.png"), c = try f.picture("red-two.png")
        let l = f.library
        l.reloadStaging()
        l.stagingSelecting = true
        for item in [c, b, a] { l.toggleSelected(item) }
        l.stagingFilter = "red"
        #expect(l.stagingSelection == [c.id, a.id])
        l.stagingFilter = ""
        #expect(l.selectedStaged == [c, a])
        l.stagingKind = .tweet
        #expect(l.stagingSelection.isEmpty)
        l.discardSelected()
        #expect(l.stagedItems.count == 3)
        l.stagingKind = nil
        l.stagingSelecting = true
        l.toggleSelected(a)
        l.stagingGrid = false
        #expect(!l.stagingSelecting && l.stagingSelection.isEmpty)
    }

    @Test func selectedCommitsShareOneHistoryEntry() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("one"), b = try f.text("two"), c = try f.text("three")
        let l = f.library
        l.reloadStaging()
        l.stagingSelecting = true
        l.toggleSelected(c)
        l.toggleSelected(a)
        l.commitSelected()
        try await f.eventually("selected commits") { try l.busy == nil && f.collection.memes.count() == 2 }
        #expect(l.undoBatches.map(\.count) == [2])
        #expect(l.stagedItems == [b])
    }

    @Test func discardFailureAndCoveredShortcutsKeepTheOpenDraft() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("one")
        try f.text("two")
        let l = f.library
        l.reloadStaging()
        l.openStaged = a.id
        try f.collection.db.exec("""
            CREATE TEMP TRIGGER reject_trash BEFORE INSERT ON undo_entry
            BEGIN SELECT RAISE(ABORT, 'no room'); END
            """)
        l.discardAndAdvance(a)
        #expect(l.errorMessage != nil && l.openStaged == a.id)
        try f.collection.db.exec("DROP TRIGGER reject_trash")
        l.openStaged = a.id
        let post = Meme(kind: .text)
        try f.collection.memes.insert(post)
        l.openDetail(post.id)
        l.discardAndAdvance(a)
        #expect(l.openStaged == a.id && l.stagedItems.count == 2)
    }

    @Test func cleanCommitChecksHiddenDuplicatesWithoutCommittingHiddenItems() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        try f.text("ocean")
        let hidden = try f.text("snow")
        let l = f.library
        l.reloadStaging()
        l.stagingFilter = "ocean"
        l.commitAllClean()
        try await f.eventually("clean commit") { l.busy == nil }
        #expect(l.stagedItems == [hidden])
        #expect(try f.collection.memes.count() == 1)
        var copy = try f.text("snow")
        copy.context = "ocean"
        try f.staging.update(copy)
        l.reloadStaging()
        l.commitAllClean()
        try await f.eventually("duplicate check") { l.busy == nil }
        #expect(l.stagedItems.count == 2)
        #expect(try f.collection.memes.count() == 1)
    }

    @Test func failedSavesAreReportedToTheEditor() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        var draft = try f.text("before")
        let m = Meme(kind: .text)
        try f.collection.memes.insert(m)
        var edited = m
        edited.context = "after"
        draft.context = "after"
        try f.collection.db.exec("""
            CREATE TEMP TRIGGER reject_update BEFORE UPDATE ON meme
            BEGIN SELECT RAISE(ABORT, 'reject edit'); END
            """)
        #expect(!f.library.update(edited))
        #expect(f.library.meme(m.id)?.context == nil)
        #expect(f.library.updateStaged(draft))
        #expect(try f.staging.get(draft.id)?.context == "after")
        try f.staging.discard(draft.id)
        #expect(!f.library.updateStaged(draft))
    }

    @Test func invalidEditLeavesNoPartialTags() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let m = Meme(kind: .text)
        try f.collection.memes.insert(m, tags: ["old"])
        f.library.openDetail(m.id)
        let editor = try #require(f.library.detailStack.last)
        editor.general = "new -bad"
        #expect(!f.library.savePost())
        #expect(try f.collection.tags.resolve("new") == nil)
        #expect(f.library.tags(of: m.id).map(\.name) == ["old"])
        editor.general = "new"
        editor.meta = "year"
        #expect(f.library.savePost())
        #expect(try f.collection.tags.resolve("year")?.kind == .meta)
        #expect(Set(f.library.tags(of: m.id).map(\.name)) == ["new", "year"])
    }

    @Test func busyCollectionStaysOpenAndTestsUseSeparatePreferences() throws {
        #expect(AppDefaults.store !== UserDefaults.standard)
        let f = try AppFixture(); defer { f.tearDown() }
        let second = f.dir.deletingLastPathComponent().appendingPathComponent("Second.memebooru")
        let original = f.collection
        f.library.busy = "Importing…"
        f.library.open(second, remember: false)
        #expect(f.library.errorMessage != nil)
        #expect(f.library.collection === original)
        #expect(!FileManager.default.fileExists(atPath: second.path))
    }

    @Test func changingCollectionsClosesThePreviousDetail() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        f.library.selection = MemeID()
        let post = Meme(kind: .text)
        try f.collection.memes.insert(post)
        f.library.openDetail(post.id)
        f.library.openStaged = "old"
        f.library.stagingSelecting = true
        f.library.stagingSelection = ["old"]
        f.library.open(f.dir.deletingLastPathComponent().appendingPathComponent("Second.memebooru"), remember: false)
        #expect(f.library.selection == nil && f.library.detailStack.isEmpty)
        #expect(f.library.openStaged == nil && f.library.stagingSelection.isEmpty)
    }

    @Test func filterByKindAndWords() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        try f.text("Привет, мир")
        try f.text("hello WORLD")
        try f.tweet("1", handle: "elonmusk", text: "rockets")
        try f.tweet("2", handle: "dril", text: nil)
        f.library.reloadStaging()
        #expect(f.library.shownStaged.count == 4)

        f.library.stagingKind = .tweet
        #expect(f.library.shownStaged.count == 2)
        f.library.stagingFilter = "@DRIL"                         // handles, any case
        #expect(f.library.shownStaged.map(\.payloadTweetID) == ["2"])

        f.library.stagingKind = nil
        f.library.stagingFilter = "мир"                           // Cyrillic, lower-cased
        #expect(f.library.shownStaged.count == 1)
        f.library.stagingFilter = "world hello"                   // every word, any order
        #expect(f.library.shownStaged.count == 1)
        f.library.stagingFilter = "world missing"
        #expect(f.library.shownStaged.isEmpty)
        f.library.stagingFilter = "   "                            // only spaces: no filter
        #expect(f.library.shownStaged.count == 4)
    }

    @Test func shownListFollowsTheListAfterChanges() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.text("one"), b = try f.text("two")
        f.library.reloadStaging()
        let before = f.library.shownStaged.map(\.id)
        #expect(Set(before) == [a.id, b.id])
        try f.text("three")
        f.library.reloadStaging()                                  // a cached list must not survive a reload
        #expect(f.library.shownStaged.count == 3)
    }

    @Test func neighboursWalkTheShownList() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        for i in 0..<3 { try f.text("item \(i)") }
        f.library.reloadStaging()
        let ids = f.library.shownStaged.map(\.id)
        #expect(f.library.stagedNeighbor(of: ids[0], -1) == nil)
        #expect(f.library.stagedNeighbor(of: ids[0], 1)?.id == ids[1])
        #expect(f.library.stagedNeighbor(of: ids[2], 1) == nil)
        #expect(f.library.stagedNeighbor(of: "missing", 1) == nil)
    }

    @Test func commitGoesStraightOnToTheNextItem() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        for i in 0..<3 { try f.text("meme \(i)") }
        f.library.reloadStaging()
        let ids = f.library.shownStaged.map(\.id)
        f.library.go(.staging)
        f.library.openStaged = ids[0]
        f.library.commitAndAdvance(f.library.shownStaged[0])
        #expect(f.library.openStaged == ids[1])                    // at once, not after the commit lands
        #expect(!f.library.stagedItems.contains { $0.id == ids[0] })
        try await f.eventually("the commit") { try f.collection.memes.count() == 1 }
        #expect(f.library.stagedItems.count == 2)
        #expect(f.library.openStaged == ids[1])                    // the reload after it doesn't close the page

        // The last one goes back to the one before it; when nothing is left the page closes.
        f.library.openStaged = ids[2]
        f.library.commitAndAdvance(try #require(f.library.stagedItems.first { $0.id == ids[2] }))
        #expect(f.library.openStaged == ids[1])
        f.library.commitAndAdvance(try #require(f.library.stagedItems.first { $0.id == ids[1] }))
        #expect(f.library.openStaged == nil)
        try await f.eventually("all commits") { try f.collection.memes.count() == 3 }
        #expect(f.library.stagedItems.isEmpty)
    }

    @Test func discardIsUndoableAndAdvances() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        try f.text("keep"); try f.text("drop")
        f.library.reloadStaging()
        let ids = f.library.shownStaged.map(\.id)
        f.library.openStaged = ids[1]
        f.library.discardAndAdvance(f.library.shownStaged[1])
        #expect(f.library.openStaged == ids[0])
        #expect(f.library.stagedItems.map(\.id) == [ids[0]])
        #expect(f.library.lastUndoLabel != nil)
        f.library.undoLast()
        #expect(Set(f.library.stagedItems.map(\.id)) == Set(ids))
    }

    @Test func backClosesThePostFirstThenTheStagedPage() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try f.text("x")
        f.library.reloadStaging()
        f.library.go(.staging)
        f.library.openStaged = item.id
        let post = Meme(kind: .text)
        try f.collection.memes.insert(post)
        f.library.openDetail(post.id)
        f.library.popDetailImmediate()
        #expect(f.library.detailStack.isEmpty && f.library.openStaged == item.id)
        f.library.popDetailImmediate()
        #expect(f.library.openStaged == nil)
        f.library.openStaged = item.id
        f.library.go(.gallery)                                     // switching pages closes it too
        #expect(f.library.openStaged == nil)
        f.library.openStaged = item.id
        f.library.typedQuery = "cats"                              // so does searching
        #expect(f.library.openStaged == nil && f.library.section == .gallery)
    }

    @Test func aStagedPageClosesWhenItsItemIsGone() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try f.text("x")
        f.library.reloadStaging()
        f.library.openStaged = item.id
        try f.staging.discard(item.id)
        f.library.reloadStaging()
        #expect(f.library.openStaged == nil)
    }

    @Test func pausingWaybackKeepsTheQueue() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let meme = Meme(kind: .text, presentation: .native, textVerbatim: "t")
        try f.collection.memes.insert(meme)
        try f.collection.wayback.enqueue(meme.id, url: "https://x.com/a/status/1")
        f.library.setWayback(enabled: false)
        #expect(f.library.waybackPending == 1)                     // paused, not forgotten
        f.library.setWayback(enabled: true)
        f.library.setWayback(enabled: false)
        #expect(try f.collection.wayback.pendingCount() == 1)
    }
}

@MainActor
@Suite struct TweetCardModelTests {
    @Test func stagedMediaGetsItsShapeWithoutOpeningFiles() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let t = try f.tweet("9", handle: "a", text: nil, sizes: [.init(order: 0, width: 1600, height: 900)], media: 1)
        let m = f.library.tweetModel(staged: t)
        #expect(m.media.count == 1)
        #expect(abs((m.media[0].aspect ?? 0) - 16.0 / 9.0) < 0.001)   // from x.com, not the 40×20 file
        #expect(m.mediaOnly)                                           // no text, not a reply: just the picture
    }

    @Test func picturesWithoutSizesAreMeasuredFromTheFile() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let t = try f.tweet("10", handle: "a", text: "words", media: 1)
        let m = f.library.tweetModel(staged: t)
        #expect(m.media.first?.aspect == 2)                            // the 40×20 PNG's header
        #expect(!m.mediaOnly)
    }

    @Test func aReplyIsNeverBareMediaUnlessChosen() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let t = try f.tweet("11", handle: "a", text: nil, media: 1, replyTo: "5")
        #expect(!f.library.tweetModel(staged: t).mediaOnly)
        f.library.reloadStaging()
        f.library.toggleTweetDisplay(staged: t)
        let again = try #require(f.library.stagedItems.first { $0.id == t.id })
        #expect(f.library.tweetModel(staged: again).mediaOnly)
    }

    @Test func titlesForTheGrid() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        #expect(try f.tweet("1", handle: "dril", text: "x").reviewTitle == "@dril")
        #expect(try f.picture("Гигачад анфас.png").reviewTitle == "Гигачад анфас")
        let long = String(repeating: "слово ", count: 40)
        #expect(try f.text("first line\nsecond").reviewTitle == "first line")
        #expect(try f.text(long).reviewTitle.count == 60)
        #expect(try f.text("   ").reviewTitle == MemeKind.text.categoryName)
    }
}
