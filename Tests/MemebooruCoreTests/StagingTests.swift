import Foundation
import Testing
@testable import MemebooruCore

@Suite struct StagingTests {
    @Test func undoTaggingOneDraftThenTheRestAfterRestart() throws {
        let t = try TempCollection(), c = t.collection, s = c.staging
        var a = try s.add(text: "first", source: "test", extraTags: ["meta"])
        a.userTags = ["Blue", "earlier"]
        try s.update(a)
        var b = try s.add(text: "second", source: "test")
        #expect(try s.addTags(["Blue", "cat", "meta"], to: [a.id, a.id, b.id]) == 2)
        #expect(try s.addTags(["cat"], to: [a.id, b.id]) == 0)
        let undo = try #require(try c.undo.lastUndoable())
        #expect(undo.count == 2 && undo.kind == "stage_tags")
        #expect(try c.undo.allBatches().count == 1)
        a.context = "edited later"
        a.suggestedTags.append("later")
        a.userTags += ["cat", "later_tag"]
        try s.update(a)
        b.textVerbatim = "edited text"
        b.userTags = ["blue", "meta", "separate"]
        try s.update(b)
        let reopened = try Collection.open(at: t.url)
        let entries = try reopened.undo.entries(of: undo.id)
        let first = try #require(entries.first)
        try reopened.undo.restoreEntry(first.id)
        a.userTags = ["Blue", "earlier", "later_tag"]
        #expect(try reopened.staging.get(a.id) == a)
        #expect(try reopened.staging.get(b.id) == b)
        #expect(try reopened.undo.entries(of: undo.id).map(\.undone) == [true, false])
        a.userTags.append("cat")
        try reopened.staging.update(a)
        #expect(try reopened.undoLast() == undo.summary)
        b.userTags = ["separate"]
        #expect(try reopened.staging.get(a.id) == a)
        #expect(try reopened.staging.get(b.id) == b)
        #expect(try reopened.undo.lastUndoable() == nil)
    }

    @Test func undoTaggingKeepsATagRemovedAndReappliedByHand() throws {
        let t = try TempCollection(), c = t.collection, s = c.staging
        var a = try s.add(text: "first", source: "test")
        try s.addTags(["cat", "dog"], to: [a.id])
        a.userTags = ["dog"]
        try s.update(a)
        a.userTags.append("cat")
        try s.update(a)
        try c.undoLast()
        #expect(try s.get(a.id)?.userTags == ["cat"])
        try s.addTags(["green"], to: [a.id])
        a.userTags = []
        try s.update(a)
        #expect(try c.undo.lastUndoable() == nil)
    }

    @Test func malformedTagsAndFailedWritesDoNotConsumeHistory() throws {
        let t = try TempCollection(), c = t.collection, s = c.staging
        let a = try s.add(text: "first", source: "test")
        let batch = try #require(try s.addTagsWithUndo(["cat"], to: [a.id]))
        try c.db.run("UPDATE staged SET user_tags = 'broken' WHERE id = ?", [a.id])
        #expect(throws: DecodingError.self) { try c.undoLast() }
        #expect(try c.undo.lastUndoable() == batch)
        #expect(try c.db.scalarString("SELECT user_tags FROM staged WHERE id = ?", [a.id]) == "broken")
        try c.db.run("UPDATE staged SET user_tags = ? WHERE id = ?", ["[\"cat\"]", a.id])
        try c.db.exec("""
            CREATE TEMP TRIGGER reject_update BEFORE UPDATE OF user_tags ON staged
            BEGIN SELECT RAISE(IGNORE); END
            """)
        #expect(try !s.update(a))
        #expect(throws: CollectionError.self) { try c.undoLast() }
        #expect(try c.undo.lastUndoable() == batch)
        #expect(try s.get(a.id)?.userTags == ["cat"])
    }

    @Test func unavailableDraftDoesNotConsumeTagUndoOrPartiallyChangeOthers() throws {
        let t = try TempCollection(), c = t.collection, s = c.staging
        let a = try s.add(text: "first", source: "test"), b = try s.add(text: "second", source: "test")
        try s.addTags(["cat"], to: [a.id, b.id])
        let batch = try #require(try c.undo.lastUndoable())
        let post = try s.commit(a.id)
        #expect(throws: CollectionError.self) { try c.undoLast() }
        #expect(try s.get(b.id)?.userTags == ["cat"])
        #expect(try c.undo.lastUndoable() == batch)
        let entries = try c.undo.entries(of: batch.id)
        #expect(entries.map(\.undone) == [false, false])
        try c.undo.restoreEntry(try #require(entries.last).id)
        #expect(try s.get(b.id) == b)
        #expect(try c.memes.tags(of: post.id).contains { $0.name == "cat" })
    }

    @Test func failingToRecordTagUndoLeavesNoChanges() throws {
        let t = try TempCollection(), c = t.collection, s = c.staging
        let a = try s.add(text: "first", source: "test"), b = try s.add(text: "second", source: "test")
        try c.db.exec("""
            CREATE TEMP TRIGGER reject_second BEFORE INSERT ON undo_entry
            WHEN (SELECT count(*) FROM undo_entry) > 0 BEGIN SELECT RAISE(ABORT, 'reject undo'); END
            """)
        #expect(throws: DatabaseError.self) { try s.addTags(["cat"], to: [a.id, b.id]) }
        #expect(try s.get(a.id) == a)
        #expect(try s.get(b.id) == b)
        #expect(try c.undo.allBatches().isEmpty)
    }

    @Test func addTagsOnlyChangesSelectedDraftsOnce() throws {
        let t = try TempCollection(), c = t.collection, staging = c.staging
        var a = try staging.add(text: "first", source: "test", context: "note", extraTags: ["Source"])
        a.userTags = ["Blue"]
        try staging.update(a)
        let b = try staging.add(text: "second", source: "test")
        let hidden = try staging.add(text: "hidden", source: "test")
        let before = try c.oplog.count()
        let ids = [a.id, b.id, a.id]
        let tags = [" blue ", "New Tag", "new_tag", "SOURCE"]
        #expect(try staging.addTags(tags, to: ids) == 2)
        #expect(try staging.addTags(tags, to: ids) == 0)
        #expect(try staging.addTags([], to: ids) == 0)
        #expect(try staging.addTags(tags, to: []) == 0)
        a.userTags.append("new_tag")
        #expect(try staging.get(a.id) == a)
        #expect(try staging.get(b.id)?.userTags == ["blue", "new_tag", "source"])
        #expect(try staging.get(hidden.id) == hidden)
        #expect(try c.oplog.count() == before)
        #expect(try c.tags.resolve("new_tag") == nil)
        let m = try staging.commit(a.id)
        #expect(try c.memes.tags(of: m.id).contains { $0.name == "new_tag" && $0.kind == .normal })
    }

    @Test func addingTagsRollsBackOnInvalidSelectionOrWriteFailure() throws {
        let t = try TempCollection(), c = t.collection, staging = c.staging
        let a = try staging.add(text: "first", source: "test")
        let b = try staging.add(text: "second", source: "test")
        let child = try staging.add(file: staging.fileURL(a), source: "test", parentID: a.id)
        #expect(throws: TagError.self) { try staging.addTags(["valid", "-invalid"], to: [a.id]) }
        for id in ["missing", child.id] {
            #expect(throws: CollectionError.self) { try staging.addTags(["tag"], to: [a.id, id]) }
        }
        try c.db.exec("""
            CREATE TEMP TRIGGER reject_tags BEFORE UPDATE OF user_tags ON staged
            WHEN OLD.text_verbatim = 'second' BEGIN SELECT RAISE(ABORT, 'reject tag'); END
            """)
        #expect(throws: DatabaseError.self) { try staging.addTags(["tag"], to: [a.id, b.id]) }
        #expect(try staging.get(a.id) == a)
        #expect(try staging.get(b.id) == b)
        #expect(try staging.get(child.id) == child)
    }

    @Test func stageCommitFlow() throws {
        let t = try TempCollection()
        let c = t.collection
        let staging = StagingArea(collection: c, analyzer: nil)
        let src = t.url.appendingPathComponent("obed.jpg")
        try Data("not really a jpeg".utf8).write(to: src)

        let item = try staging.add(file: src, source: "test", date: Date(timeIntervalSince1970: 1_650_000_000), extraTags: ["source_unknown"])
        #expect(item.kind == .image && item.ext == "jpg")
        #expect(item.suggestedTags == ["2022", "picture", "source_unknown"])
        #expect(try staging.count() == 1)
        #expect(FileManager.default.fileExists(atPath: staging.fileURL(item).path))

        var edited = item
        edited.userTags = ["stalin", "child"]
        edited.textExact = "обед"
        try staging.update(edited)

        let meme = try staging.commit(item.id)
        #expect(try staging.count() == 0)
        #expect(!FileManager.default.fileExists(atPath: staging.fileURL(item).path))
        let tags = try c.memes.tags(of: meme.id)
        #expect(tags.map(\.name) == ["2022", "picture", "source_unknown", "child", "stalin"])
        #expect(tags.filter { $0.kind == .meta }.map(\.name) == ["2022", "picture", "source_unknown"])
        #expect(try c.memes.get(meme.id)?.textExact == "обед")
        let asset = try c.memes.primaryAsset(of: meme.id)
        #expect(asset?.sha256 == item.sha256)
        #expect(c.media.exists(sha256: item.sha256, ext: "jpg"))
    }

    @Test func detectsExactDuplicateOfCommittedMeme() throws {
        let t = try TempCollection()
        let staging = StagingArea(collection: t.collection, analyzer: nil)
        let src = t.url.appendingPathComponent("a.png")
        try Data("same bytes".utf8).write(to: src)
        let first = try staging.add(file: src, source: "test")
        let meme = try staging.commit(first.id)
        let again = try staging.add(file: src, source: "test")
        #expect(try staging.duplicates(of: again) == [DuplicateHit(memeID: meme.id, match: .exact)])
        let third = try staging.add(file: src, source: "test")
        #expect(try staging.duplicates(of: third).contains { $0.match == .stagedExact(id: again.id) })
        try staging.discard(again.id); try staging.discard(third.id)
        #expect(try staging.count() == 0)
    }

    @Test func textMemeFromString() throws {
        let t = try TempCollection()
        let staging = StagingArea(collection: t.collection, analyzer: nil)
        let item = try staging.add(text: "Анекдот про Штирлица", source: "paste")
        #expect(item.kind == .text && item.textVerbatim == "Анекдот про Штирлица" && item.info.phash != nil)
        let m = try staging.commit(item.id, tags: ["stirlitz", "text"])
        #expect(try t.collection.search.search("\"штирлица\"").memes.map(\.id) == [m.id])
    }

    @Test func folderImportSkipsUnsupported() throws {
        let t = try TempCollection()
        let dir = t.url.appendingPathComponent("in")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dir.appendingPathComponent("a.jpg"))
        try Data("y".utf8).write(to: dir.appendingPathComponent("sub/b.mp4"))
        try Data("z".utf8).write(to: dir.appendingPathComponent("c.exe"))
        let staging = StagingArea(collection: t.collection, analyzer: nil)
        let r = try FolderImporter(staging: staging).importFiles([dir])
        #expect(r.staged.map(\.kind) == [.image, .video])
        #expect(r.skipped.count == 1)
        #expect(r.staged.allSatisfy { $0.suggestedTags.contains("source_unknown") })
    }
}
