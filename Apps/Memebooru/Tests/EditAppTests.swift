import Foundation
import CoreGraphics
import ImageIO
import Testing
import SwiftUI
import MemebooruCore
@testable import Memebooru

/// Cropping the way the editor sheet does it.
@MainActor
@Suite(.serialized) struct EditAppTests {
    #if os(macOS)
    @Test func applyingWhileTypingUsesTheFocusedMargin() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try framed(f)
        f.library.reloadStaging()
        f.library.editTarget = .staged(item.id)
        let view = NSHostingView(rootView: EditSheet(target: .staged(item.id)).environment(f.library))
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 980, height: 680),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.alphaValue = 0
        defer { window.orderOut(nil); window.contentView = nil }
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        func firstField(_ v: NSView) -> NSTextField? {
            if let field = v as? NSTextField, field.isEditable { return field }
            for child in v.subviews { if let field = firstField(child) { return field } }
            return nil
        }
        try await f.eventually("automatic crop") { firstField(view)?.stringValue == "10" }
        let left = try #require(firstField(view))
        try #require(window.makeFirstResponder(left))
        try await f.eventually("active field") { left.currentEditor() != nil }
        let editor = try #require(left.currentEditor() as? NSTextView)
        editor.insertText("18", replacementRange: NSRange(location: 0, length: 2))
        try await f.eventually("typed margin") { left.stringValue == "18" }
        try #require(editor === window.firstResponder)
        // Send the click only to this offscreen window, without leaving the field or pressing Return.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: view.bounds.width - 64, y: 40),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            window.sendEvent(event)
        }
        try await f.eventually("Apply") { f.library.editTarget == nil && f.library.busy == nil }
        #expect(f.library.errorMessage == nil)
        let saved = try f.staging.get(item.id)?.edit?.crop
        #expect(saved == PixelRect(x: 18, y: 10, width: 52, height: 40))
    }

    @Test func editorSheetSizesAreIndependentOfTheParentWindow() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let staged = try f.picture("crop.png")
        let other = try f.picture("other.png")
        f.library.reloadStaging()
        func size(_ sheet: some View, parentWidth: CGFloat) -> CGSize {
            NSHostingView(rootView: sheet
                .environment(f.library)
                .environment(\.archiveLayout, ArchiveLayout(width: parentWidth))).fittingSize
        }
        let crop = EditSheet(target: .staged(staged.id))
        let combine = CompositeEditor(target: .new([staged.id, other.id]))
        let regularCrop = size(crop, parentWidth: 1280)
        let regularCombine = size(combine, parentWidth: 1280)
        #expect(regularCrop.width >= 980 && regularCombine.width >= 900)
        for width in [CGFloat(750), 480] {
            #expect(size(crop, parentWidth: width) == regularCrop)
            #expect(size(combine, parentWidth: width) == regularCombine)
        }
    }
    #endif

    @Test func exportsOnlyReplaceTheConfirmedFile() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try f.picture("a.png")
        let meme = try f.staging.commit(item.id)
        let a = try #require(f.library.primaryAsset(of: meme.id))
        let file = Library.Export.file(a)
        let convert = Library.Export.convert(meme.id, .png)
        let dir = f.dir.deletingLastPathComponent()
        let previous = dir.appendingPathComponent("keep.png")
        let wrong = dir.appendingPathComponent("keep.jpeg")
        let bytes = Data("previous".utf8)
        try bytes.write(to: previous)
        let folder = dir.appendingPathComponent("folder.png")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for choice in [file, convert] {
            #expect(throws: CollectionError.self) { try choice.write(to: wrong, in: f.collection, analyzer: f.library.analyzer) }
            #expect(throws: CollectionError.self) { try choice.write(to: folder, in: f.collection, analyzer: f.library.analyzer) }
        }
        #expect(try Data(contentsOf: previous) == bytes)
        let out = dir.appendingPathComponent("out.PNG")
        try convert.write(to: out, in: f.collection, analyzer: f.library.analyzer)
        #expect(try MediaStore.sha256(of: out) == a.sha256)
        try file.write(to: previous, in: f.collection, analyzer: f.library.analyzer)
        #expect(try MediaStore.sha256(of: previous) == a.sha256)
        try bytes.write(to: previous)
        try f.collection.media.remove(sha256: a.sha256, ext: a.ext)
        #expect(throws: (any Error).self) { try file.write(to: previous, in: f.collection, analyzer: f.library.analyzer) }
        #expect(try Data(contentsOf: previous) == bytes)
    }

    @Test func sharedRenderCleansUpOnFailureAndAfterSharing() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library
        let data = Data("render".utf8)
        let blob = try f.collection.media.put(data: data, ext: "jpg")
        let a = Asset(memeID: MemeID(), role: .render, sha256: blob.sha256, ext: "jpg", mime: "image/jpeg", bytes: blob.bytes)
        #expect(throws: CollectionError.self) { try Library.SharedFile(name: "../tweet.jpg") }
        let file = try Library.SharedFile(name: "tweet.jpg")
        defer { file.remove() }
        l.export(.file(a), to: file.url, sharing: file)
        try await f.eventually("share sheet ready") { l.sharedExport?.url == file.url }
        #expect(try Data(contentsOf: file.url) == data)
        file.remove()
        l.sharedExport = nil
        #expect(!FileManager.default.fileExists(atPath: file.url.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: blob.url) == data)

        let failed = try Library.SharedFile(name: "tweet.jpg")
        defer { failed.remove() }
        try FileManager.default.removeItem(at: blob.url)
        l.export(.file(a), to: failed.url, sharing: failed)
        try await f.eventually("export failure") { l.busy == nil }
        #expect(l.errorMessage != nil && l.sharedExport == nil)
        #expect(!FileManager.default.fileExists(atPath: failed.url.deletingLastPathComponent().path))
    }

    /// A picture with a plain 10-px margin round a checkerboard.
    private func framed(_ f: AppFixture) throws -> StagedItem {
        let w = 80, h = 60
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        for y in 0..<40 { for x in 0..<60 where (x / 5 + y / 5) % 2 == 0 {
            ctx.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1)); ctx.fill(CGRect(x: 10 + x, y: 10 + y, width: 1, height: 1))
        } }
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); CGImageDestinationFinalize(dest)
        let url = f.dir.deletingLastPathComponent().appendingPathComponent("framed.png")
        try (data as Data).write(to: url)
        return try f.staging.add(file: url, source: "test")
    }

    @Test func detectApplyAndUndoOnAStagedPicture() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try framed(f)
        f.library.reloadStaging()
        let src = try #require(f.library.editSource(.staged(item.id)))
        #expect(src.kind == .image && src.edit == nil)
        let found = try #require(await f.library.detectBorders(src))
        #expect(found == PixelRect(x: 10, y: 10, width: 60, height: 40))
        let frame = try #require(await f.library.editFrame(src, at: 0.1))
        #expect(frame.size == PixelSize(width: 80, height: 60))

        f.library.editTarget = .staged(item.id)
        f.library.applyEdit(.staged(item.id), MediaEdit(crop: found))
        #expect(f.library.editTarget == nil)                                        // the sheet closes at once
        try await f.eventually("the crop") { f.library.stagedItems.first?.info.width == 60 }
        let edited = try #require(f.library.stagedItems.first)
        #expect(edited.edit?.crop == found)
        // Opened again, the editor starts from the original, with the crop shown.
        let again = try #require(f.library.editSource(.staged(item.id)))
        #expect(again.edit?.crop == found && again.url != f.staging.fileURL(edited))

        f.library.applyEdit(.staged(item.id), nil)
        try await f.eventually("the original back") { f.library.stagedItems.first?.sha256 == item.sha256 }
    }

    @Test func savedPostsToo() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let item = try framed(f)
        let meme = try f.staging.commit(item.id)
        f.library.runSearch(reset: true)
        let src = try #require(f.library.editSource(.meme(meme.id)))
        #expect(src.edit == nil)
        f.library.applyEdit(.meme(meme.id), MediaEdit(crop: PixelRect(x: 10, y: 10, width: 60, height: 40)))
        try await f.eventually("the crop") { (try f.collection.memes.primaryAsset(of: meme.id))?.width == 60 }
        #expect(f.library.aspect(for: try #require(f.library.meme(meme.id))) == 1.5)
        #expect(f.library.editSource(.meme(meme.id))?.edit != nil)
    }

    @Test func resettingCropAndTrimOnlyDiscardsTheMatchingInputs() {
        let fields = EditFields()
        let left = fields.binding("Left", showing: "0")
        let end = fields.binding("End", showing: "0:06.000")
        left.wrappedValue = "18"
        end.wrappedValue = "4.875"
        fields.clearMargins()
        #expect(left.wrappedValue == "0" && end.wrappedValue == "4.875")
        left.wrappedValue = "32"
        end.wrappedValue = "bad"
        #expect(!fields.finishTime("End", value: .constant(6000)))
        fields.clearMargins()
        #expect(fields.error != nil)
        left.wrappedValue = "12"
        fields.clearTime()
        #expect(fields.error == nil && end.wrappedValue == "0:06.000" && left.wrappedValue == "12")
    }

    @Test func typingAnInvalidTimeDoesNotMoveTheTrimHandles() {
        var range = TimeRange(startMs: 620, endMs: 3670)
        var scrubs = [Int64]()
        let bar = TrimBar(fields: EditFields(), durationMs: 4000, range: Binding(get: { range }, set: { range = $0 }),
                          peaks: nil, onScrub: { scrubs.append($0) })
        for ms: Int64 in [-1, 3670, 95_700] { bar.enter(start: true, ms: ms) }
        for ms: Int64 in [0, 620, 4001] { bar.enter(start: false, ms: ms) }
        #expect(range == TimeRange(startMs: 620, endMs: 3670) && scrubs.isEmpty)
        bar.enter(start: true, ms: 500)
        bar.enter(start: false, ms: 4000)
        #expect(range == TimeRange(startMs: 500, endMs: 4000) && scrubs == [500, 4000])
    }

    @Test func timeFields() {
        #expect(TimeField.format(0) == "0:00.000" && TimeField.format(62_345) == "1:02.345")
        #expect(TimeField.parse("1:02.345") == 62_345 && TimeField.parse("2.5") == 2500 && TimeField.parse("0,25") == 250)
        #expect(TimeField.parse("abc") == nil && TimeField.parse("-1") == nil && TimeField.parse("1:2:3") == nil)
        for invalid in [":2", "2:", "1::2", "nan", "inf", "1e100", "1e100:00"] {
            #expect(TimeField.parse(invalid) == nil)
        }
    }
}

@MainActor
@Suite(.serialized) struct PostSearchTests {
    @Test func deletedPostsStayInHistoryAndCannotBeDeletedAgain() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let post = Meme(kind: .text, textVerbatim: "preview")
        try c.memes.insert(post)
        l.reloadAll()
        #expect(l.delete(post.id))
        let batch = try #require(l.undoBar)
        l.go(.history)
        let preview = try #require(l.undoEntries(of: batch.id).first)
        #expect(preview.meme?.textVerbatim == "preview" && preview.meme?.deletedAt != nil)
        l.openDetail(post.id)
        #expect(l.detailStack.isEmpty)
        #expect(!l.delete(post.id))
        #expect(try c.undo.allBatches() == [batch])
        l.errorMessage = nil
        try c.db.exec("""
            CREATE TEMP TRIGGER fail_restore BEFORE UPDATE OF deleted_at ON meme
            BEGIN SELECT RAISE(ABORT, 'unable to restore'); END
            """)
        l.restoreUndoEntry(preview.id)
        #expect(l.errorMessage?.contains("unable to restore") == true)
        #expect(try c.memes.get(post.id)?.deletedAt != nil)
        #expect(l.undoBar == batch && l.undoEntries(of: batch.id).first?.entry.undone == false)
        try c.db.exec("DROP TRIGGER fail_restore")
        l.errorMessage = nil
        l.restoreUndoEntry(preview.id)
        l.openDetail(post.id)
        #expect(l.detailStack.last?.saved.deletedAt == nil && l.detailStack.count == 1)
    }

    @Test func deletingNestedPostClosesOnlyItsOccurrences() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let a = Meme(kind: .text), b = Meme(kind: .text), third = Meme(kind: .text)
        for post in [a, b, third] { try c.memes.insert(post) }
        l.reloadAll()
        l.openDetail(a.id)
        l.openDetail(b.id)
        l.openDetail(third.id)
        l.openDetail(b.id)
        l.detailStack.last?.context = "saved"
        #expect(l.delete(b.id))
        #expect(l.detailStack.map(\.id) == [a.id, third.id])
        #expect(l.selection == a.id)
        l.popDetailImmediate()
        #expect(l.detailStack.map(\.id) == [a.id])
        l.undoLast()
        #expect(l.meme(b.id)?.context == "saved")
        #expect(l.detailStack.map(\.id) == [a.id])
    }

    @Test func undoingACommitClosesItsEditorAndPreservesTheUnderlyingPost() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let first = Meme(kind: .text)
        try c.memes.insert(first)
        let summary = try c.commitStaged([f.text("child")])
        l.reloadAll()
        l.showUndo(summary)
        let child = try #require(l.results.first { $0.id != first.id })
        l.openDetail(first.id)
        l.openDetail(child.id)
        l.detailStack.last?.context = "keep before undo"
        l.undoLast()
        #expect(l.detailStack.map(\.id) == [first.id])
        #expect(try c.memes.get(child.id)?.context == "keep before undo")
        #expect(try c.memes.get(child.id)?.deletedAt != nil)
        #expect(l.results.map(\.id) == [first.id])
        #expect(l.go(.gallery))
    }

    @Test func replyCyclesAndDeletedParentsDoNotReappearInThreads() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let a = Meme(kind: .tweet), b = Meme(kind: .tweet)
        try c.memes.insert(a)
        try c.memes.insert(b)
        try c.memes.addRelation(Relation(from: a.id, to: b.id, kind: .replyTo))
        try c.memes.addRelation(Relation(from: b.id, to: a.id, kind: .replyTo))
        try c.memes.addRelation(Relation(from: a.id, to: b.id, kind: .quote))
        #expect(l.replyAncestors(of: a.id).map(\.id) == [b.id])
        #expect(Set(l.relatedPosts(of: b.id).map(\.id)).count == 3)
        #expect(l.delete(b.id))
        #expect(l.replyAncestors(of: a.id).isEmpty)
        #expect(l.quotedTweet(of: a.id) == nil)
        #expect(l.relatedPosts(of: a.id).isEmpty)
        l.undoLast()
        #expect(l.replyParent(of: a.id)?.id == b.id)
        #expect(l.quotedTweet(of: a.id)?.id == b.id)
    }

    @Test func discardedThreadHasOneNamedRestoreActionInHistory() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let root = try f.tweet("101", handle: "example", text: "reply")
        let url = f.dir.deletingLastPathComponent().appendingPathComponent("parent.json")
        try Data("{}".utf8).write(to: url)
        let child = try f.staging.add(file: url, source: "test", kind: .tweet, parentID: root.id)
        let note = try f.text("another draft")
        try c.discardStaged([root, note])
        l.go(.history)
        let batch = try #require(l.undoBatches.first)
        let rows = l.undoEntries(of: batch.id)
        #expect(rows.count == 2)
        let tweet = try #require(rows.first { $0.draft?.id == root.id })
        #expect(tweet.draft?.reviewTitle == "@example")
        l.restoreUndoEntry(tweet.id)
        #expect(l.stagedItems.map(\.id) == [root.id])
        #expect(try f.staging.chain(of: root.id).map(\.id) == [child.id])
        #expect(l.undoEntries(of: batch.id).filter { $0.entry.undone }.count == 1)
        #expect(try f.staging.get(note.id) == nil)
    }

    #if os(macOS)
    @Test func keyboardCompletesTheSelectedTagWithoutSubmittingOtherTerms() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library
        try f.collection.memes.insert(Meme(kind: .image), tags: ["snow", "snowfall"])
        l.reloadAll()
        l.query = "blue -snzz sea"
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 440, height: 300),
                              styleMask: .titled, backing: .buffered, defer: false)
        defer { window.orderOut(nil); window.contentView = nil }
        let host = NSHostingView(rootView: SearchBox(availableHeight: 300).environment(l))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        func field(in view: NSView) -> NSTextField? {
            if let text = view as? NSTextField, text.isEditable { return text }
            for child in view.subviews { if let text = field(in: child) { return text } }
            return nil
        }
        try await f.eventually("editable search field", timeout: 2) { field(in: host) != nil }
        let text = try #require(field(in: host))
        window.makeFirstResponder(text)
        try await f.eventually("search focus", timeout: 2) { window.firstResponder is NSTextView }
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 8, length: 0))
        try await f.eventually("initial search", timeout: 2) { !l.searchPending }
        try await Task.sleep(for: .milliseconds(250))
        func press(_ character: String, _ key: UInt16) async throws {
            try await Task.sleep(for: .milliseconds(100))
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: key == 36 ? [] : [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: key))
            window.sendEvent(event)
        }
        try await press("\u{F701}", 125)
        try await press("\u{F701}", 125)
        try await press("\r", 36)
        try await f.eventually("keyboard completion", timeout: 2) { editor.string == "blue -snowfall sea" }
        #expect(l.query == "blue -snowfall sea")
        #expect(window.firstResponder === editor)
        #expect(editor.selectedRange() == NSRange(location: 15, length: 0))
    }
    #endif

    @Test func explicitTagSearchAndDeletionRefreshTheVisibleIndexImmediately() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let sky = Meme(kind: .image), sea = Meme(kind: .image)
        try c.memes.insert(sky, tags: ["sky"])
        try c.memes.insert(sea, tags: ["sea"])
        l.reloadAll()
        l.search(tag: "sky")
        #expect(l.results.map(\.id) == [sky.id])
        #expect(l.delete(sky.id))
        #expect(l.memeCount == 1 && l.resultCount == 0)
        #expect(l.tags.first { $0.tag.name == "sky" }?.isDead == true)
        #expect(l.suggestions(for: "sk").isEmpty)
        l.undoLast()
        #expect(l.memeCount == 2 && l.resultCount == 1)
        #expect(l.suggestions(for: "sk").first?.usage == 1)
        #expect(l.results.map(\.id) == [sky.id])
    }

    @Test func addingAndRemovingAnAliasUpdatesAnOpenSearch() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, post = Meme(kind: .image)
        try f.collection.memes.insert(post, tags: ["sky"])
        l.reloadAll()
        l.query = "clouds"
        l.runSearch(reset: true)
        #expect(l.results.isEmpty)
        let tag = try #require(l.tags.first { $0.tag.name == "sky" }?.tag)
        l.addAlias("clouds", to: tag)
        #expect(l.results.map(\.id) == [post.id])
        #expect(l.suggestions(for: "cl").first?.isAlias == true)
        l.removeAlias("clouds")
        #expect(l.results.isEmpty && l.suggestions(for: "cl").isEmpty)
    }

    @Test func tweetDeletionRequiresTheReviewedSetAndPreservesThreadContext() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let tweet = Meme(kind: .tweet), hidden = Meme(kind: .tweet), text = Meme(kind: .text)
        try c.memes.insert(tweet)
        try c.memes.insert(hidden, tags: [Collection.chainTag])
        try c.memes.insert(text, tags: ["tweet"])
        l.reloadAll()
        #expect(l.memeCount == 2 && l.resultCount == 2)
        l.search(tag: Collection.chainTag)
        #expect(l.memeCount == 2 && l.resultCount == 1)
        l.removeTag(hidden.id, Collection.chainTag)
        #expect(l.memeCount == 3 && l.resultCount == 0)
        try c.memes.addTag(hidden.id, Collection.chainTag)
        l.reloadAll()
        let draft = try f.tweet("111", handle: "example", text: "pending")
        l.typedQuery = "only_some_posts"
        let request = try #require(l.reviewTweetDeletion())
        #expect(request.count == 1)
        #expect(try c.memes.count() == 3)
        try c.memes.delete(tweet.id)
        let replacement = Meme(kind: .tweet)
        try c.memes.insert(replacement)
        l.deleteTweets(request)
        #expect(l.errorMessage != nil && l.undoBar == nil)
        #expect(try c.memes.count() == 3)
        l.errorMessage = nil
        l.openDetail(replacement.id)
        let updated = try #require(l.reviewTweetDeletion())
        l.deleteTweets(updated)
        #expect(l.errorMessage == nil && l.detailStack.isEmpty)
        #expect(try c.memes.get(replacement.id)?.deletedAt != nil)
        #expect(try c.memes.get(text.id)?.deletedAt == nil)
        #expect(try c.memes.get(hidden.id)?.deletedAt == nil)
        #expect(try f.staging.get(draft.id) != nil)
        l.undoLast()
        #expect(try c.memes.count() == 3)
        let next = f.dir.deletingLastPathComponent().appendingPathComponent("Other.memebooru")
        l.open(next, remember: false)
        try f.collection.memes.insert(replacement)
        l.deleteTweets(updated)
        #expect(l.errorMessage != nil)
        #expect(try f.collection.memes.count() == 1)
    }

    @Test func navigationSavesPostEditsAndKeepsUneditedFields() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let a = Meme(kind: .text, textVerbatim: "old body", context: "old context")
        let b = Meme(kind: .text)
        try c.memes.insert(a, tags: ["keep", "remove", "elsewhere"])
        try c.memes.insert(b)
        l.runSearch(reset: true)
        l.openDetail(a.id)
        let editor = try #require(l.detailStack.last)
        editor.verbatim = "new body"
        editor.general = "keep elsewhere fresh"
        editor.meta = "year"
        var external = a
        external.context = "new context"
        try c.memes.update(external)
        try c.memes.addTag(a.id, "later")
        try c.memes.removeTag(a.id, "elsewhere")
        l.openDetailReplacing(b.id)
        #expect(l.detailStack.count == 1 && l.detailStack.last?.id == b.id)
        #expect(try c.memes.get(a.id)?.textVerbatim == "new body")
        #expect(try c.memes.get(a.id)?.context == "new context")
        #expect(Set(l.tags(of: a.id).map(\.name)) == ["keep", "fresh", "year", "later"])
        l.detailStack.last?.context = "saved by back"
        l.popDetailImmediate()
        #expect(try c.memes.get(b.id)?.context == "saved by back")
        l.openDetail(a.id)
        l.detailStack.last?.context = "kept on search"
        l.typedQuery = "fresh"
        #expect(l.detailStack.isEmpty)
        #expect(try c.memes.get(a.id)?.context == "kept on search")
    }

    @Test func invalidInputPreventsNavigationAndPartialWrites() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let a = Meme(kind: .text, textVerbatim: "original"), b = Meme(kind: .text)
        try c.memes.insert(a, tags: ["old"])
        try c.memes.insert(b)
        l.openDetail(a.id)
        let editor = try #require(l.detailStack.last)
        editor.verbatim = "unsaved"
        editor.general = "new -bad"
        l.popDetailImmediate()
        l.openDetailReplacing(b.id)
        l.openDetail(b.id)
        l.typedQuery = "different"
        l.go(.history)
        let second = f.dir.deletingLastPathComponent().appendingPathComponent("Second.memebooru")
        l.open(second, remember: false)
        #expect(l.collection === c && l.query.isEmpty && l.section == .gallery)
        #expect(l.detailStack.count == 1 && l.detailStack.last === editor)
        #expect(editor.verbatim == "unsaved" && editor.general == "new -bad")
        #expect(try c.memes.get(a.id)?.textVerbatim == "original")
        #expect(try c.tags.resolve("new") == nil)
        #expect(!l.delete(a.id))
        #expect(try c.memes.get(a.id)?.deletedAt == nil)
        editor.cancelTags()
        l.go(.history)
        #expect(l.detailStack.isEmpty && l.section == .history)
        #expect(try c.memes.get(a.id)?.textVerbatim == "unsaved")
        #expect(try c.memes.tags(of: a.id).map(\.name) == ["old"])
    }

    @Test func nestedPostAndFailedSaveKeepTheCorrectEditor() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let a = Meme(kind: .text), b = Meme(kind: .text)
        try c.memes.insert(a)
        try c.memes.insert(b)
        l.go(.duplicates)
        l.openDetail(a.id)
        #expect(l.postBackTitle == "Duplicates")
        l.detailStack.last?.context = "parent"
        l.openDetail(b.id)
        #expect(l.postBackTitle == "Back")
        #expect(try c.memes.get(a.id)?.context == "parent")
        l.detailStack.last?.text = "child"
        try c.db.exec("""
            CREATE TEMP TRIGGER fail_note BEFORE UPDATE ON meme
            BEGIN SELECT RAISE(ABORT, 'unable to write note'); END
            """)
        l.popDetailImmediate()
        #expect(l.errorMessage != nil && l.detailStack.last?.text == "child")
        #expect(try c.memes.get(b.id)?.textExact == nil)
        try c.db.exec("DROP TRIGGER fail_note")
        l.popDetailImmediate()
        #expect(l.detailStack.last?.id == a.id && l.detailStack.last?.context == "parent")
        #expect(try c.memes.get(b.id)?.textExact == "child")
    }

    @Test func noteEditsRecheckSearchAndSurviveDeleteUndo() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library, c = f.collection
        let post = Meme(kind: .text, textVerbatim: "island")
        try c.memes.insert(post)
        l.query = "island"
        l.runSearch(reset: true)
        l.openDetail(post.id)
        #expect(l.postPosition(post.id) == "1 of 1" && l.postBackTitle == "Search")
        l.detailStack.last?.verbatim = "forest"
        #expect(l.savePost() && l.results.isEmpty)
        l.detailStack.last?.context = "important"
        #expect(l.delete(post.id))
        l.popDetailImmediate()
        l.undoLast()
        #expect(try c.memes.get(post.id)?.context == "important")
        #expect(try c.memes.get(post.id)?.deletedAt == nil)
    }

    @Test func browsingPastTheFirstPageSurvivesRefreshAndTagRemoval() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library
        let posts = (1...83).map { Meme(kind: .text, createdAt: Int64($0)) }
        for post in posts { try f.collection.memes.insert(post, tags: ["ocean"]) }
        l.query = "ocean"
        #expect(l.searchPending)
        #expect(l.submitSearch())
        #expect(!l.searchPending && l.results.count == 80 && l.resultCount == 83)
        #expect(l.postPosition(posts[4].id) == "79 of 83")
        l.openDetail(posts[4].id)
        l.openDetailReplacing(posts[3].id)
        let next = try #require(l.neighbor(of: posts[3].id, 1))
        #expect(next == posts[2].id)
        l.openDetailReplacing(next)
        l.runSearch(reset: true)
        #expect(l.neighbor(of: next, 1) == posts[1].id)
        l.removeTag(next, "ocean")
        l.popDetailImmediate()
        l.reloadAll()
        #expect(l.resultCount == 82)
        #expect(l.results.map(\.id) == posts.reversed().map(\.id).filter { $0 != next })
        l.openDetail(posts[1].id)
        l.openDetailReplacing(posts[0].id)
        l.popDetailImmediate()
        #expect(l.selection == posts[0].id)
        l.search(tag: "oce*")
        #expect(l.selection == nil && l.results.count == 80)
    }

    @Test func oldGridCannotAppendToANewSearchDuringDebounce() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let l = f.library
        let oldest = Meme(kind: .text, createdAt: 0)
        try f.collection.memes.insert(oldest, tags: ["ocean"])
        for i in 1...80 { try f.collection.memes.insert(Meme(kind: .text, createdAt: Int64(i))) }
        l.runSearch(reset: true)
        let last = try #require(l.results.last)
        #expect(l.nextCursor != nil)
        l.query = "ocean"
        l.loadMoreIfNeeded(currentID: last.id)
        #expect(!l.results.contains { $0.id == oldest.id })
        l.runSearch(reset: true)
        #expect(l.results.map(\.id) == [oldest.id] && l.nextCursor == nil)
    }
}
