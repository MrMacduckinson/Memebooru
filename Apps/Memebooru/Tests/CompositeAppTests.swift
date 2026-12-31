import Foundation
import Testing
import MemebooruCore
@testable import Memebooru

/// Combining pictures the way the Staging screens do it.
@MainActor
@Suite(.serialized) struct CompositeAppTests {
    @Test func chooseCombineAndLandOnTheNewItem() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.picture("a.png", width: 40, height: 80), b = try f.picture("b.png", width: 40, height: 80)
        let text = try f.text("words")
        f.library.reloadStaging()
        f.library.go(.staging)

        f.library.stagingSelecting = true
        f.library.toggleSelected(b); f.library.toggleSelected(a); f.library.toggleSelected(text)
        #expect(f.library.stagingSelection == [b.id, a.id, text.id])          // in the order they were clicked
        #expect(f.library.selectedStaged.filter(Library.combinable).count == 2)
        f.library.toggleSelected(text)                                          // a second click takes it back out
        #expect(f.library.stagingSelection == [b.id, a.id])

        let target = CompositeTarget.new(f.library.stagingSelection)
        #expect(f.library.compositeParts(target).count == 2)
        f.library.applyComposite(target, layout: CompositeLayout(.column), order: [1, 0])   // a above b after all
        try await f.eventually("the combined item") { f.library.stagedItems.contains { $0.payload.composite != nil } }
        let c = try #require(f.library.stagedItems.first { $0.payload.composite != nil })
        #expect(f.library.openStaged == c.id)
        #expect(!f.library.stagingSelecting && f.library.stagingSelection.isEmpty)
        #expect(c.info.width == 40 && c.info.height == 160)
        #expect(f.library.stagedItems.count == 2)                                // the combined one and the text
        #expect(f.library.lastUndoLabel == "Combined 2 pictures")
    }

    @Test func relayoutAndSplitAStagedOne() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.picture("a.png", width: 50, height: 50), b = try f.picture("b.png", width: 50, height: 50)
        let c = try f.staging.combine([a.id, b.id], layout: CompositeLayout(.row))
        f.library.reloadStaging()
        #expect(f.library.currentLayout(.staged(c.id)) == CompositeLayout(.row))
        f.library.applyComposite(.staged(c.id), layout: CompositeLayout(.column, gap: 4), order: [0, 1])
        try await f.eventually("the new layout") { f.library.stagedItems.first { $0.id == c.id }?.info.height == 104 }

        let item = try #require(f.library.stagedItems.first { $0.id == c.id })
        f.library.openStaged = item.id
        f.library.splitStaged(item)
        #expect(f.library.busy != nil)
        f.library.splitStaged(item)
        try await f.eventually("the split pictures") { f.library.busy == nil }
        #expect(f.library.errorMessage == nil)
        #expect(f.library.stagedItems.count == 2 && f.library.stagedItems.allSatisfy { $0.payload.composite == nil })
        #expect(f.library.openStaged.map { id in f.library.stagedItems.contains { $0.id == id } } == true)
        f.library.undoLast()
        #expect(f.library.stagedItems.map(\.id) == [c.id])
    }

    @Test func finishingASplitDoesNotReopenAClosedDraft() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.picture("a.png"), b = try f.picture("b.png")
        let combined = try f.staging.combine([a.id, b.id])
        f.library.reloadStaging()
        f.library.openStaged = combined.id
        f.library.splitStaged(combined)
        f.library.openStaged = nil
        try await f.eventually("split after leaving") { f.library.busy == nil }
        #expect(f.library.openStaged == nil && f.library.stagedItems.count == 2)
    }

    @Test func savedPostsCanBeRelaidOut() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.picture("a.png", width: 60, height: 30), b = try f.picture("b.png", width: 60, height: 30)
        let c = try f.staging.combine([a.id, b.id])
        let meme = try f.staging.commit(c.id)
        f.library.runSearch(reset: true)
        #expect(f.library.compositeParts(.meme(meme.id)).count == 2)
        #expect(f.library.currentLayout(.meme(meme.id))?.arrangement == .column)     // two wide pictures: stacked
        f.library.openDetail(meme.id)
        f.library.detailStack.last?.context = "keep across relayout"
        f.library.applyComposite(.meme(meme.id), layout: CompositeLayout(.row), order: [1, 0])
        try await f.eventually("the new picture") { try f.library.busy == nil && f.collection.memes.primaryAsset(of: meme.id)?.width == 120 }
        #expect(f.library.detailStack.last?.saved.payload.composite?.layout.arrangement == .row)
        f.library.popDetailImmediate()
        #expect(f.library.currentLayout(.meme(meme.id))?.arrangement == .row)
        #expect(try f.collection.memes.get(meme.id)?.context == "keep across relayout")
        #expect(f.library.aspect(for: try #require(f.library.meme(meme.id))) == 4)
    }

    @Test func combiningFromAPicturesPage() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.picture("a.png")
        f.library.reloadStaging()
        f.library.stagingKind = .image
        f.library.openStaged = a.id
        f.library.startCombining(with: a)
        #expect(f.library.openStaged == nil && f.library.stagingSelecting && f.library.stagingSelection == [a.id])
        #expect(f.library.stagingKind == nil)                                       // every kind of item shows, to pick from
        f.library.stagingSelecting = false
        #expect(f.library.stagingSelection.isEmpty)
    }

    @Test func onlyPlainPicturesCombine() throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let a = try f.picture("a.png"), b = try f.picture("b.png")
        let c = try f.staging.combine([a.id, b.id])
        #expect(!Library.combinable(c))                                           // already combined
        #expect(!Library.combinable(try f.text("t")))
        #expect(!Library.combinable(try f.tweet("1", handle: "x", text: "y")))
        #expect(Library.combinable(try f.picture("d.png")))
    }
}

// MARK: - Duplicate review

@MainActor
@Suite(.serialized) struct DuplicateReviewTests {
    private func scan(_ f: AppFixture) async throws -> DuplicateCluster {
        for _ in 0..<3 { try f.staging.commit(f.text("same text").id) }
        f.library.runSearch(reset: true)
        f.library.scanDuplicates()
        try await f.eventually("duplicate scan") { f.library.busy == nil }
        let group = try #require(f.library.duplicateClusters.first)
        try #require(group.members.count == 3)
        return group
    }

    @Test func switchingCollectionsInvalidatesThePreviousScan() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let cluster = try await scan(f)
        let l = f.library
        l.open(f.dir.deletingLastPathComponent().appendingPathComponent("Second.memebooru"), remember: false)
        #expect(l.duplicateClusters.isEmpty && l.containments.isEmpty)
        // Synced collections can share post IDs.
        for id in cluster.members { try f.collection.memes.insert(Meme(id: id, kind: .text)) }
        l.keep(cluster.members[0], in: cluster)
        l.dismiss(cluster)
        #expect(l.errorMessage != nil)
        #expect(try f.collection.memes.count() == 3)
        #expect(try f.collection.db.scalarInt("SELECT count(*) FROM dismissed_pair") == 0)
    }

    @Test func staleMembersPreventDeletionAndLinking() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let cluster = try await scan(f)
        let l = f.library, c = f.collection
        let first = cluster.members[0], last = cluster.members[2]
        try c.memes.delete(last)
        l.markVariants(cluster)
        #expect(l.errorMessage != nil)
        #expect(try c.memes.relations(of: first).isEmpty)
        try c.memes.undelete(last)

        let other = try c.media.put(data: Data("replacement".utf8), ext: "txt")
        try c.memes.putAsset(Asset(memeID: last, role: .primary, sha256: other.sha256, ext: "txt",
                                   mime: "text/plain", bytes: other.bytes))
        l.errorMessage = nil
        l.keep(first, in: cluster)
        #expect(l.errorMessage != nil)
        #expect(try c.memes.count() == 3)
        #expect(try c.memes.relations(of: first).isEmpty)
    }

    @Test func failedDeletionLeavesNoLinksOrPartialUpdates() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        f.library.go(.duplicates)
        let cluster = try await scan(f)
        let l = f.library, c = f.collection
        let first = cluster.members[0]
        try c.db.exec("""
            CREATE TEMP TRIGGER reject_delete BEFORE UPDATE OF deleted_at ON meme
            BEGIN SELECT RAISE(ABORT, 'delete failed'); END
            """)
        l.keep(first, in: cluster)
        #expect(l.errorMessage?.contains("delete failed") == true)
        #expect(l.duplicateClusters == [cluster])
        #expect(try c.memes.count() == 3)
        #expect(try c.memes.relations(of: first).isEmpty)
        #expect(try c.undo.lastUndoable() == nil)
        try c.db.exec("DROP TRIGGER reject_delete")
        l.errorMessage = nil
        l.keep(first, in: cluster)
        #expect(l.errorMessage == nil && l.duplicateClusters.isEmpty)
        #expect(try c.memes.count() == 1)
        #expect(try c.memes.relations(of: first).count == 2)
        let batch = try #require(try c.undo.lastUndoable())
        let previews = l.undoEntries(of: batch.id)
        #expect(Set(previews.compactMap { $0.meme?.id }) == Set(cluster.members.dropFirst()))
        l.undoLast()
        #expect(try c.memes.count() == 3)
        #expect(try c.memes.relations(of: first).isEmpty)
        try await f.eventually("scan after undo") { l.busy == nil }
        #expect(Set(l.duplicateClusters.first?.members ?? []) == Set(cluster.members))
    }

    @Test func missingFilesAndFailedScansAreReported() async throws {
        let f = try AppFixture(); defer { f.tearDown() }
        let cluster = try await scan(f)
        let l = f.library, c = f.collection
        let file = try #require(try c.memes.primaryAsset(of: cluster.members[0]))
        try c.media.remove(sha256: file.sha256, ext: file.ext)
        l.keep(cluster.members[0], in: cluster)
        #expect(l.errorMessage != nil)
        #expect(try c.memes.count() == 3)

        l.errorMessage = nil
        try c.db.exec("CREATE TEMP TABLE dismissed_pair (invalid INTEGER)")
        l.scanDuplicates()
        try await f.eventually("failed scan") { l.busy == nil }
        #expect(l.errorMessage != nil)
    }
}
