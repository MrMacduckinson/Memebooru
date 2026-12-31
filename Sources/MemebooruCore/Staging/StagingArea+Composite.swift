import Foundation

/// The meta tag every combined meme carries.
public let compositeTag = "combined"

extension StagingArea {
    /// The pictures a combined staged item is made of, in order.
    public func parts(_ item: StagedItem) -> [URL] {
        extras(item).filter { $0.role == .part }.sorted { $0.order < $1.order }.map(\.url)
    }

    /// Pixel sizes of the pictures a combined staged item (or the given staged pictures) is made of.
    public func partSizes(_ urls: [URL]) -> [PixelSize] {
        urls.map { url in
            let s = analyzer.flatMap { try? $0.platform.images.imageSize(url) }
                ?? analyzer.flatMap { a in (try? a.converter.raster(url, maxSide: 0)).map { ($0.width, $0.height) } }
            return PixelSize(width: s?.0 ?? 1, height: s?.1 ?? 1)
        }
    }

    /// Several staged pictures become one staged meme: the combined picture is drawn from them, and the
    /// pictures themselves go inside it (kept at full quality, so the layout can be changed any time).
    /// Their tags and words are merged. One undo step brings the separate pictures back — unless
    /// `undoable` is false: then the pictures are simply dropped (for a combine committed straight away, as
    /// the Telegram bot does with albums, where an undo would bring back items nobody ever saw staged).
    @discardableResult
    public func combine(_ ids: [String], layout: CompositeLayout? = nil, undoable: Bool = true) throws -> StagedItem {
        guard let analyzer else { throw CollectionError("combining needs the media tools") }
        let items = try ids.map { id -> StagedItem in
            guard let i = try get(id) else { throw CollectionError("no staged item \(id)") }
            guard i.kind == .image, i.payload.composite == nil else { throw CollectionError("Choose individual pictures to combine.") }
            return i
        }
        guard items.count >= 2 else { throw CollectionError("combining needs at least two pictures") }
        guard Set(ids).count == ids.count else { throw CollectionError("a picture can be in a combined meme only once") }
        for item in items { try MediaStore.verify(fileURL(item), sha256: item.sha256) }
        let files = items.map { fileURL($0) }
        let layout = layout ?? .suggested(for: partSizes(files))
        let made = try CompositeRenderer(converter: analyzer.converter).render(files, layout: layout)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mb-combine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let stem = items[0].originalName.map { ($0 as NSString).deletingPathExtension } ?? "combined"
        let out = tmp.appendingPathComponent(MediaStore.fileName("\(stem) +\(items.count - 1)", ext: made.ext))
        try made.data.write(to: out)

        func joined(_ k: KeyPath<StagedItem, String?>) -> String? {
            let parts = items.compactMap { $0[keyPath: k]?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        let extras = files.enumerated().map { StagedExtra(role: .part, order: $0.offset, url: $0.element) }
        return try fileTransaction { changes in
            guard try items.allSatisfy({ try get($0.id) == $0 }) else { throw CollectionError("staged pictures changed") }
            var item = try add(file: out, source: items[0].source, originalName: out.lastPathComponent, kind: .image,
                               textExact: joined(\.textExact), textVerbatim: joined(\.textVerbatim), context: joined(\.context),
                               payload: .composite(CompositePayload(layout: layout, partCount: items.count)), extras: extras)
            changes.created.append(item.id)
            // The parts' own tags (their year, not today's), plus "combined".
            item.suggestedTags = Array(Set(items.flatMap { $0.suggestedTags } + [MemeKind.image.metaTag, compositeTag])).sorted()
            item.userTags = Self.ordered(items.flatMap { $0.userTags })
            guard try update(item) else { throw CollectionError("Could not save the combined picture's tags.") }

            guard undoable else {
                for i in items { try discard(i.id, files: &changes) }
                return item
            }
            let batch = try collection.undo.begin(kind: "combine", summary: "Combine \(items.count) pictures")
            for i in items { try discardToTrash(i.id, batch: batch, files: &changes) }
            try collection.undo.record(batch, op: "stage_created", data: item.id)
            try collection.undo.finish(batch, summary: "Combined \(items.count) pictures")
            return item
        }
    }

    /// Draws a combined staged item again with another layout (or other parts order).
    @discardableResult
    public func recombine(_ id: String, layout: CompositeLayout, order: [Int]? = nil) throws -> StagedItem {
        guard let analyzer else { throw CollectionError("combining needs the media tools") }
        guard let item = try get(id), item.payload.composite != nil else { throw CollectionError("not a combined picture") }
        guard item.edit == nil else { throw CollectionError("Undo the crop before changing the layout.") }
        let files = try checkedExtras(item).filter { $0.role == .part }.map(\.url)
        if let order, order.sorted() != Array(files.indices) { throw CollectionError("the new order must use every picture once") }
        let ordered = order?.map { files[$0] } ?? files
        let made = try CompositeRenderer(converter: analyzer.converter).render(ordered, layout: layout)
        return try replacingFiles(of: item) { draft, updated in
            let fm = FileManager.default
            if order != nil {
                let hashes = updated.attachmentHashes
                for file in files {
                    try fm.removeItem(at: draft.appendingPathComponent(file.lastPathComponent))
                    updated.attachmentHashes?[file.lastPathComponent] = nil
                }
                for (i, file) in ordered.enumerated() {
                    let name = "part_\(i).\(file.pathExtension)"
                    try fm.copyItem(at: file, to: draft.appendingPathComponent(name))
                    updated.attachmentHashes?[name] = hashes?[file.lastPathComponent]
                }
            }
            let new = draft.appendingPathComponent("file.\(made.ext)")
            try fm.removeItem(at: draft.appendingPathComponent(fileURL(item).lastPathComponent))
            try made.data.write(to: new)
            updated.payload = .composite(CompositePayload(layout: layout, partCount: files.count))
            return new
        }
    }

    /// A combined staged item back into its separate pictures (each with the combined item's tags and
    /// words). One undo step makes it combined again.
    @discardableResult
    public func split(_ id: String) throws -> [StagedItem] {
        guard let item = try get(id), item.payload.composite != nil else { throw CollectionError("not a combined picture") }
        let files = try checkedExtras(item).filter { $0.role == .part }.map(\.url)
        let stem = item.originalName.map { ($0 as NSString).deletingPathExtension.replacingOccurrences(of: #" \+\d+$"#, with: "", options: .regularExpression) } ?? "part"
        return try fileTransaction { changes in
            guard try get(id) == item else { throw CollectionError("staged picture changed") }
            let batch = try collection.undo.begin(kind: "split", summary: "Split a combined picture")
            var out: [StagedItem] = []
            for (i, f) in files.enumerated() {
                var p = try add(file: f, source: item.source, originalName: MediaStore.fileName("\(stem) \(i + 1)", ext: f.pathExtension), kind: .image,
                                textExact: item.textExact, textVerbatim: item.textVerbatim, context: item.context)
                changes.created.append(p.id)
                p.suggestedTags = item.suggestedTags.filter { $0 != compositeTag }
                p.userTags = item.userTags
                guard try update(p) else { throw CollectionError("Could not save the picture's tags.") }
                try collection.undo.record(batch, op: "stage_created", data: p.id)
                out.append(p)
            }
            try discardToTrash(item.id, batch: batch, files: &changes)
            try collection.undo.finish(batch, summary: "Split into \(files.count) pictures")
            return out
        }
    }

    /// Prepare a complete replacement off to the side. Keep the old directory until SQLite commits.
    func replacingFiles(of item: StagedItem, prepare: (URL, inout StagedItem) throws -> URL) throws -> StagedItem {
        guard let analyzer else { throw CollectionError("editing needs the media tools") }
        let fm = FileManager.default
        let live = directory.appendingPathComponent(item.id, isDirectory: true)
        let draft = directory.appendingPathComponent(".draft-\(UUID())", isDirectory: true)
        let backup = directory.appendingPathComponent(".previous-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: draft) }
        try fm.copyItem(at: live, to: draft)
        var updated = item
        // A pre-v10 draft acquires its first attachment checksums when its files are edited.
        if item.attachmentHashes == nil {
            updated.attachmentHashes = [:]
            for extra in try checkedExtras(item) {
                let name = extra.url.lastPathComponent
                updated.attachmentHashes?[name] = try MediaStore.sha256(of: draft.appendingPathComponent(name))
            }
        }
        let file = try prepare(draft, &updated)
        updated.ext = file.pathExtension
        updated.mime = MediaType.detect(url: file)?.mime ?? item.mime
        updated.sha256 = try MediaStore.sha256(of: file)
        updated.bytes = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        updated.info = analyzer.analyze(file, kind: item.kind)
        if let n = item.originalName { updated.originalName = MediaStore.fileName((n as NSString).deletingPathExtension, ext: updated.ext) }
        do {
            try db.transaction {
                guard try get(item.id) == item else { throw CollectionError("staged item changed during the edit") }
                try db.run("""
                    UPDATE staged SET sha256=?, ext=?, mime=?, bytes=?, width=?, height=?, duration_ms=?, dhash=?, phash=?, codecs=?,
                                      original_name=?, payload=?, edit=?, attachment_hashes=? WHERE id=?
                    """, [updated.sha256, updated.ext, updated.mime, updated.bytes, updated.info.width, updated.info.height, updated.info.durationMs, updated.info.dhash, updated.info.phash,
                          updated.info.codecs, updated.originalName, try updated.payload.encodeJSON(), updated.edit?.json,
                          try updated.attachmentJSON(), updated.id])
                guard db.changes == 1 else { throw CollectionError("Could not save the edited draft.") }
                try fm.moveItem(at: live, to: backup)
                try fm.moveItem(at: draft, to: live)
            }
        } catch {
            if fm.fileExists(atPath: backup.path) {
                if fm.fileExists(atPath: live.path) { try fm.moveItem(at: live, to: draft) }
                try fm.moveItem(at: backup, to: live)
            }
            throw error
        }
        try? fm.removeItem(at: backup)
        return updated
    }

    static func ordered(_ a: [String]) -> [String] {
        var seen: Set<String> = []
        return a.filter { seen.insert($0).inserted }
    }
}

extension Collection {
    /// The pictures a combined meme is made of, in order.
    public func parts(of id: MemeID) throws -> [Asset] {
        try memes.assets(of: id).filter { $0.role == .part }.sorted { $0.order < $1.order }
    }

    private func checkedParts(of meme: Meme) throws -> [Asset] {
        let parts = try parts(of: meme.id)
        try meme.payload.composite?.checkParts(parts.map(\.order))
        for p in parts { try MediaStore.verify(media.url(sha256: p.sha256, ext: p.ext), sha256: p.sha256) }
        return parts
    }

    /// A combined meme back into separate memes, one per picture, in order: each an image meme with the
    /// picture as its file and the combined meme's tags (but "combined"), words, context and created date.
    /// The combined meme goes to the trash. One undo step brings it back and removes the separate ones.
    @discardableResult
    public func splitComposite(_ id: MemeID, analyzer: MediaAnalyzer?) throws -> [MemeID] {
        guard let meme = try memes.get(id), meme.deletedAt == nil, meme.payload.composite != nil else {
            throw CollectionError("not a combined picture")
        }
        let parts = try checkedParts(of: meme)
        let tags = try memes.tags(of: id).filter { $0.name != compositeTag }
        let stem = try memes.primaryAsset(of: id)?.originalName.map {
            ($0 as NSString).deletingPathExtension.replacingOccurrences(of: #" \+\d+$"#, with: "", options: .regularExpression)
        } ?? "part"
        let batch = try undo.begin(kind: "split", summary: "Split a combined meme")
        var made: [MemeID] = []
        do {
            try db.transaction {
                guard try memes.get(id) == meme, try self.parts(of: id) == parts, try memes.tags(of: id).filter({ $0.name != compositeTag }) == tags else {
                    throw CollectionError("The combined post changed. Reopen the editor.")
                }
                for (i, p) in parts.enumerated() {
                    let m = Meme(kind: .image, presentation: meme.presentation, createdAt: meme.createdAt,
                                 textExact: meme.textExact, textVerbatim: meme.textVerbatim, context: meme.context)
                    try memes.insert(m)
                    for t in tags { try memes.addTag(m.id, t.name, kind: t.kind) }
                    try memes.addAsset(Asset(memeID: m.id, role: .primary, sha256: p.sha256, ext: p.ext, mime: p.mime,
                                             width: p.width, height: p.height, bytes: p.bytes, dhash: p.dhash, phash: p.phash,
                                             originalName: MediaStore.fileName("\(stem) \(i + 1)", ext: p.ext), codecs: p.codecs))
                    try undo.record(batch, op: "create_meme", data: m.id.rawValue)
                    made.append(m.id)
                }
                try memes.delete(id)
                try undo.record(batch, op: "delete_meme", data: id.rawValue)
            }
        } catch {
            try? undo.finish(batch)          // the transaction took its entries with it: no empty step is left
            throw error
        }
        try undo.finish(batch, summary: "Split into \(parts.count) pictures")
        for p in parts {
            _ = try? analyzer?.ensureThumbnail(for: media.url(sha256: p.sha256, ext: p.ext), sha256: p.sha256, kind: .image, in: media)
        }
        return made
    }

    /// Draws a combined meme again with another layout or order of its pictures. The new picture
    /// replaces the old one (both stay in the media store; the change syncs like any edit).
    @discardableResult
    public func recombine(_ id: MemeID, layout: CompositeLayout, order: [Int]? = nil, analyzer: MediaAnalyzer) throws -> Asset {
        guard let meme = try memes.get(id), meme.deletedAt == nil, meme.payload.composite != nil else { throw CollectionError("not a combined picture") }
        let (old, original) = try formats(of: id)
        guard old?.edit == nil, original == nil || original?.sha256 == old?.sha256 else {
            throw CollectionError("Undo the crop before changing the layout.")
        }
        let originals = try checkedParts(of: meme)
        var parts = originals
        if let order {
            guard order.sorted() == Array(parts.indices) else { throw CollectionError("the new order must use every picture once") }
            parts = order.map { parts[$0] }
        }
        let made = try CompositeRenderer(converter: analyzer.converter).render(parts.map { media.url(sha256: $0.sha256, ext: $0.ext) }, layout: layout)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mb-recombine-\(UUID().uuidString).\(made.ext)")
        try made.data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let info = analyzer.analyze(tmp, kind: .image)
        let stored = try media.put(tmp, ext: made.ext, move: false)
        let primary = Asset(memeID: id, role: .primary, sha256: stored.sha256, ext: stored.ext,
                            mime: MediaType.detect(ext: stored.ext)?.mime ?? "image/png",
                            width: info.width, height: info.height, bytes: stored.bytes, dhash: info.dhash, phash: info.phash,
                            originalName: old?.originalName.map { MediaStore.fileName(($0 as NSString).deletingPathExtension, ext: made.ext) })
        let saved = try db.transaction {
            guard try self.parts(of: id) == originals, try memes.primaryAsset(of: id) == old,
                  try memes.asset(of: id, role: .original) == original else {
                throw CollectionError("The pictures changed. Reopen the editor.")
            }
            let saved = try memes.putAsset(primary)
            if original != nil {
                var base = primary
                base.role = .original
                try memes.putAsset(base)
            }
            if order != nil {
                for (i, var p) in parts.enumerated() { p.order = i; try memes.putAsset(p) }
            }
            // Rendering can take seconds. Merge the layout into the latest notes and text.
            guard var current = try memes.get(id), current.deletedAt == nil, current.payload == meme.payload else {
                throw CollectionError("The combined post changed. Reopen the editor.")
            }
            current.payload = .composite(CompositePayload(layout: layout, partCount: parts.count))
            try memes.update(current)
            return saved
        }
        _ = try? analyzer.ensureThumbnail(for: stored.url, sha256: stored.sha256, kind: .image, in: media)
        return saved
    }
}
