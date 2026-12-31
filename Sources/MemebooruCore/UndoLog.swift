import Foundation

/// Persistent, cross-restart undo for bulk actions. Each action is a batch of reversible entries.
public final class UndoLog: @unchecked Sendable {
    public struct Batch: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let kind: String
        public let summary: String
        public let createdAt: Int64
        public let count: Int
        public var undone: Bool = false
    }

    /// One reversible item inside a batch (e.g. a single deleted post).
    public struct Entry: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let op: String
        public let data: String?
        public let undone: Bool
        /// The meme this entry restores, when it references one directly (for a preview thumbnail).
        public var memeID: String? {
            if op == "delete_duplicate", let data {
                return try? JSONDecoder().decode(DuplicateDeletion.self, from: Data(data.utf8)).removed.rawValue
            }
            return (op == "delete_meme" || op == "create_meme") ? data : nil
        }
        public var tagAddition: TagAddition? {
            guard op == "stage_tags", let data else { return nil }
            return try? JSONDecoder().decode(TagAddition.self, from: Data(data.utf8))
        }
        public var removedDraft: StagedItem? {
            guard op == "stage_removed" else { return nil }
            return try? StagedItemDTO.decode(data)
        }
    }

    public struct TagAddition: Codable, Sendable {
        public let id: String
        public var tags: [String]

        func encoded() throws -> String {
            String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        }
    }

    private let db: Database
    private unowned let collection: Collection

    init(db: Database, collection: Collection) { self.db = db; self.collection = collection }

    // MARK: - Recording

    @discardableResult
    public func begin(kind: String, summary: String) throws -> Int64 {
        // One locked unit: another thread's insert in between would hand us its row id.
        try db.sync {
            try db.run("INSERT INTO undo_batch(kind, summary, created_at) VALUES (?,?,?)", [kind, summary, Clock.nowMillis()])
            return db.lastInsertRowID
        }
    }

    func record(_ batch: Int64, op: String, data: String?) throws {
        try db.run("INSERT INTO undo_entry(batch_id, op, data) VALUES (?,?,?)", [batch, op, data])
        guard db.changes == 1 else { throw CollectionError("Could not record this action in History.") }
    }

    private struct DuplicateDeletion: Codable {
        let kept: MemeID
        let removed: MemeID
        let kind: Relation.Kind
        let operation: String
    }

    // A relation can be re-added with the same note and creation date. Compare its winning sync operation.
    private func relationOperation(_ kept: MemeID, _ removed: MemeID, _ kind: Relation.Kind) throws -> String? {
        try db.scalarString("""
            SELECT o.op_id FROM field_clock f JOIN oplog o
              ON o.hlc=f.hlc AND o.entity=f.entity AND o.entity_id=f.entity_id AND o.field=f.field
            WHERE f.entity='relation' AND f.entity_id=? AND f.field='state'
            ORDER BY o.seq DESC LIMIT 1
            """, ["\(kept.rawValue)|\(removed.rawValue)|\(kind.rawValue)"])
    }

    func recordDuplicate(_ batch: Int64, kept: MemeID, removed: MemeID, kind: Relation.Kind) throws {
        let exists = try db.scalarInt("""
            SELECT 1 FROM relation WHERE from_id=? AND to_id=? AND kind=? AND deleted_at IS NULL
            """, [kept.rawValue, removed.rawValue, kind.rawValue])
        guard exists == 0 else {
            try record(batch, op: "delete_meme", data: removed.rawValue)
            return
        }
        try collection.memes.addRelation(Relation(from: kept, to: removed, kind: kind))
        guard let operation = try relationOperation(kept, removed, kind) else {
            throw CollectionError("Could not identify the new relation.")
        }
        let deletion = DuplicateDeletion(kept: kept, removed: removed, kind: kind, operation: operation)
        try record(batch, op: "delete_duplicate", data: String(decoding: try JSONEncoder().encode(deletion), as: UTF8.self))
    }

    /// Once the user removes a tag, a later re-add belongs to the new edit.
    func forgetRemovedTags(on id: String, keeping tags: [String]) throws {
        let rows = try db.query("""
            SELECT id, batch_id, data FROM undo_entry
            WHERE op = 'stage_tags' AND undone = 0 AND json_valid(data) AND json_extract(data, '$.id') = ?
            """, [id]) { ($0.int64(0), $0.int64(1), try JSONDecoder().decode(TagAddition.self, from: $0.data(2))) }
        for (entry, batch, original) in rows {
            var change = original
            change.tags.removeAll { !tags.contains($0) }
            if change.tags.isEmpty {
                try markUndone(entry, in: batch)
            } else if change.tags != original.tags {
                try db.run("UPDATE undo_entry SET data = ? WHERE id = ?", [try change.encoded(), entry])
                guard db.changes == 1 else { throw CollectionError("Could not update tag history.") }
            }
        }
    }

    /// Finalize a batch's summary + count, or delete it if empty.
    public func finish(_ batch: Int64, summary: String? = nil) throws {
        let n = try db.scalarInt("SELECT count(*) FROM undo_entry WHERE batch_id = ?", [batch])
        if n == 0 { try db.run("DELETE FROM undo_batch WHERE id = ?", [batch]); return }
        try db.run("UPDATE undo_batch SET count = ?" + (summary != nil ? ", summary = ?" : "") + " WHERE id = ?",
                   summary != nil ? [n, summary!, batch] : [n, batch])
    }

    // MARK: - Query

    public func lastUndoable() throws -> Batch? {
        try db.first("SELECT id, kind, summary, created_at, count, undone FROM undo_batch WHERE undone = 0 ORDER BY id DESC LIMIT 1", [], Self.batch)
    }

    /// Full history, newest first (for the "Recently deleted" page).
    public func allBatches() throws -> [Batch] {
        try db.query("SELECT id, kind, summary, created_at, count, undone FROM undo_batch ORDER BY id DESC", [], Self.batch)
    }

    /// The reversible items of a batch, oldest first.
    public func entries(of batchID: Int64) throws -> [Entry] {
        try db.query("SELECT id, op, data, undone FROM undo_entry WHERE batch_id = ? ORDER BY id", [batchID]) {
            Entry(id: $0.int64("id"), op: $0.string("op"), data: $0.optString("data"), undone: $0.int("undone") != 0)
        }
    }

    private static func batch(_ r: Row) -> Batch {
        Batch(id: r.int64("id"), kind: r.string("kind"), summary: r.string("summary"),
              createdAt: r.int64("created_at"), count: r.int("count"), undone: r.int("undone") != 0)
    }

    // MARK: - Undo

    /// Reverse the most recent un-undone batch. Returns its summary.
    @discardableResult
    public func undoLast() throws -> String? {
        guard let batch = try lastUndoable() else { return nil }
        try undo(batch.id)
        return batch.summary
    }

    public func undo(_ batchID: Int64) throws {
        try collection.staging.fileTransaction { files in
            guard let kind = try pendingKind(batchID) else { return }
            if kind == "discard" {
                try restoreDiscard(in: batchID, files: &files)
                return
            }
            // reverse order; skip entries already restored individually
            let entries = try db.query("SELECT id, op, data FROM undo_entry WHERE batch_id = ? AND undone = 0 ORDER BY id DESC", [batchID]) {
                ($0.int64("id"), $0.string("op"), $0.optString("data"))
            }
            for (eid, op, data) in entries {
                try apply(op: op, data: data, batchID: batchID, files: &files)
                try db.run("UPDATE undo_entry SET undone = 1 WHERE id = ?", [eid])
            }
            try db.run("UPDATE undo_batch SET undone = 1 WHERE id = ?", [batchID])
        }
    }

    /// A discarded tweet and its hidden context are one item, even in older per-file history.
    public func restoreEntry(_ entryID: Int64) throws {
        try collection.staging.fileTransaction { files in
            guard let e = try db.first("SELECT batch_id, op, data, undone FROM undo_entry WHERE id = ?", [entryID], {
                (batch: $0.int64("batch_id"), op: $0.string("op"), data: $0.optString("data"), undone: $0.int("undone") != 0)
            }), !e.undone, let kind = try pendingKind(e.batch) else { return }
            if kind == "discard" {
                let draft = try StagedItemDTO.decode(e.data)
                try restoreDiscard(in: e.batch, rootID: draft.parentID ?? draft.id, files: &files)
                return
            }
            try apply(op: e.op, data: e.data, batchID: e.batch, files: &files)
            try markUndone(entryID, in: e.batch)
        }
    }

    // Both Restore and Restore all operate on whole draft families. Two different replies may
    // have a copy of the same quoted tweet, so only draft IDs define membership and conflicts.
    private func restoreDiscard(in batch: Int64, rootID: String? = nil, files: inout StagingArea.FileChanges) throws {
        // Skip unrelated drafts before decoding. Unidentifiable entries still fail closed.
        let rows = try db.query("""
            SELECT e.id, e.op, e.data, e.undone, s.id, s.parent_id
            FROM undo_entry e LEFT JOIN staged s ON s.id = json_extract(e.data, '$.item.id')
            WHERE e.batch_id = ?1 AND (?2 IS NULL OR
                coalesce(json_extract(e.data, '$.item.parentID'), json_extract(e.data, '$.item.id'), ?2) = ?2)
            ORDER BY e.id DESC
            """, [batch, rootID]) { row in
            guard row.string(1) == "stage_removed" else { throw CollectionError("Unknown discarded item.") }
            return (id: row.int64(0), item: try StagedItemDTO.decode(row.optString(2)), undone: row.int(3) != 0,
                    present: !row.isNull(4), parent: row.optString(5))
        }
        let staging = collection.staging
        let groups = Dictionary(grouping: rows) { $0.item.parentID ?? $0.item.id }
        for (root, drafts) in groups {
            guard drafts.contains(where: { !$0.undone }) else { continue }
            guard drafts.contains(where: { $0.item.id == root && $0.item.parentID == nil }) else {
                throw CollectionError("The original draft is missing from this action.")
            }
            for draft in drafts {
                // Older versions could restore one reply. Keep any edits made since then.
                if draft.undone {
                    guard draft.present, draft.parent == draft.item.parentID else {
                        throw CollectionError("A previously restored draft is no longer in this thread.")
                    }
                    continue
                }
                guard !draft.present else { throw CollectionError("This draft is already in Staging.") }
                try staging.restore(draft.item, fromTrash: batch, files: &files)
                guard db.changes == 1 else { throw CollectionError("Could not restore a draft.") }
                try markEntryUndone(draft.id)
            }
        }
        try finishIfRestored(batch)
    }

    private func markEntryUndone(_ entry: Int64) throws {
        try db.run("UPDATE undo_entry SET undone = 1 WHERE id = ?", [entry])
        guard db.changes == 1 else { throw CollectionError("Could not update History.") }
    }

    private func markUndone(_ entry: Int64, in batch: Int64) throws {
        try markEntryUndone(entry)
        try finishIfRestored(batch)
    }

    private func finishIfRestored(_ batch: Int64) throws {
        try db.run("""
            UPDATE undo_batch SET undone = 1 WHERE id = ?
            AND NOT EXISTS (SELECT 1 FROM undo_entry WHERE batch_id = ? AND undone = 0)
            """, [batch, batch])
    }

    private func pendingKind(_ id: Int64) throws -> String? {
        guard let batch = try db.first("SELECT count, kind FROM undo_batch WHERE id = ? AND undone = 0", [id], {
            (count: $0.int(0), kind: $0.string(1))
        }) else { return nil }
        guard batch.count > 0 else { throw CollectionError("This action hasn't finished yet.") }
        return batch.kind
    }

    private func apply(op: String, data: String?, batchID: Int64, files: inout StagingArea.FileChanges) throws {
        switch op {
        case "stage_tags":
            guard let data else { throw CollectionError("Missing draft tag history.") }
            try collection.staging.undoTags(JSONDecoder().decode(TagAddition.self, from: Data(data.utf8)))
        case "create_meme":                              // undo a creation → soft delete
            if let id = data { try collection.memes.delete(MemeID(id)) }
        case "delete_meme":                              // undo a deletion → restore
            if let id = data { try collection.memes.undelete(MemeID(id)) }
        case "delete_duplicate":
            guard let data else { throw CollectionError("Missing duplicate history.") }
            let d = try JSONDecoder().decode(DuplicateDeletion.self, from: Data(data.utf8))
            try collection.memes.undelete(d.removed)
            if try relationOperation(d.kept, d.removed, d.kind) == d.operation {
                try collection.memes.removeRelation(from: d.kept, to: d.removed, kind: d.kind)
            }
        case "stage_removed":                            // undo a discard → restore row + files
            let item = try StagedItemDTO.decode(data)
            try collection.staging.restore(item, fromTrash: batchID, files: &files)
        case "stage_created":                            // undo a combine / split → drop what it made
            if let id = data { try collection.staging.discard(id, files: &files) }
        default: throw CollectionError("This version cannot undo that action.")
        }
    }
}

/// Serializable staged item for the undo log.
struct StagedItemDTO: Codable {
    let item: StagedItem

    static func decode(_ data: String?) throws -> StagedItem {
        guard let data else { throw CollectionError("missing discarded item") }
        return try JSONDecoder().decode(Self.self, from: Data(data.utf8)).item
    }
}
