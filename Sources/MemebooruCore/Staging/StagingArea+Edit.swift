import Foundation

extension StagingArea {
    /// The untouched file of an edited staged item (nil when it isn't edited).
    public func original(_ item: StagedItem) -> URL? {
        extras(item).first { $0.role == .original }?.url
    }

    /// The file edits start from: the kept original, or the item's own file.
    public func editSource(_ item: StagedItem) -> URL { original(item) ?? fileURL(item) }

    /// Crops / trims a staged item now, so everything that shows it shows the result; the original
    /// stays beside it (and goes into the collection with it). nil or an empty edit puts the original back.
    @discardableResult
    public func applyEdit(_ id: String, _ edit: MediaEdit?) throws -> StagedItem {
        guard let analyzer else { throw CollectionError("editing needs the media tools") }
        guard let item = try get(id) else { throw CollectionError("no staged item \(id)") }
        guard MediaEditor.canCrop(item.kind) || MediaEditor.canTrim(item.kind) else { throw CollectionError("\(item.kind.rawValue) can't be cropped or trimmed") }
        let edit = edit?.isEmpty == true ? nil : edit
        let original = try checkedExtras(item).first { $0.role == .original }?.url
        guard edit != nil || original != nil else { return item }
        let base = original ?? fileURL(item)
        if original == nil { try MediaStore.verify(base, sha256: item.sha256) }
        let made = try edit.map { try MediaEditor(analyzer: analyzer).apply(base, kind: item.kind, edit: $0) }
        defer { if let made { try? FileManager.default.removeItem(at: made.deletingLastPathComponent()) } }
        return try replacingFiles(of: item) { draft, updated in
            let fm = FileManager.default
            let current = draft.appendingPathComponent(fileURL(item).lastPathComponent)
            let kept = draft.appendingPathComponent(original?.lastPathComponent ?? "original_0.\(item.ext)")
            if original == nil {
                try fm.moveItem(at: current, to: kept)
                updated.attachmentHashes?[kept.lastPathComponent] = item.sha256
            } else if fm.fileExists(atPath: current.path) {
                try fm.removeItem(at: current)
            }
            updated.edit = edit
            if edit == nil { updated.attachmentHashes?[kept.lastPathComponent] = nil }
            let new = draft.appendingPathComponent("file.\((made ?? kept).pathExtension)")
            try fm.moveItem(at: made ?? kept, to: new)
            return new
        }
    }
}

extension Collection {
    /// Crops / trims a saved post. The file it's made from — the kept original, or the current file,
    /// which is kept as the original from now on — is never touched, so the edit can be changed or
    /// undone (nil / empty) any time. Synced like any change of files.
    @discardableResult
    public func applyEdit(_ id: MemeID, _ edit: MediaEdit?, analyzer: MediaAnalyzer) throws -> Asset {
        guard let meme = try memes.get(id), meme.deletedAt == nil, let primary = try memes.primaryAsset(of: id) else {
            throw CollectionError("This post is no longer available.")
        }
        guard MediaEditor.canCrop(meme.kind) || MediaEditor.canTrim(meme.kind) else { throw CollectionError("\(meme.kind.rawValue) can't be cropped or trimmed") }
        let original = try memes.asset(of: id, role: .original)
        let edit = edit?.isEmpty == true ? nil : edit
        guard edit != nil || primary.edit != nil else { return primary }        // not edited, nothing to undo
        if primary.edit != nil {
            guard let original, primary.sourceSHA256 == nil || primary.sourceSHA256 == original.sha256 else {
                throw CollectionError("The original for this edit is missing or has changed.")
            }
        }
        let base = original ?? primary
        let baseURL = media.url(sha256: base.sha256, ext: base.ext)
        try MediaStore.verify(baseURL, sha256: base.sha256)
        var made: URL?
        defer { if let made { try? FileManager.default.removeItem(at: made.deletingLastPathComponent()) } }
        let new: Asset
        if let edit {
            let out = try MediaEditor(analyzer: analyzer).apply(baseURL, kind: meme.kind, edit: edit,
                                                                name: (primary.originalName as NSString?)?.deletingPathExtension ?? "edited")
            made = out
            let info = analyzer.analyze(out, kind: meme.kind)
            let stored = try media.put(out, move: false)
            new = Asset(memeID: id, role: .primary, sha256: stored.sha256, ext: stored.ext,
                        mime: MediaType.detect(ext: stored.ext)?.mime ?? primary.mime,
                        width: info.width, height: info.height, durationMs: info.durationMs, bytes: stored.bytes,
                        dhash: info.dhash, phash: info.phash, originalName: out.lastPathComponent, codecs: info.codecs,
                        sourceSHA256: base.sha256, sourceExt: base.ext == stored.ext ? nil : base.ext,
                        sourceCodecs: base.ext == stored.ext ? nil : base.codecs, edit: edit)
        } else if base.compatibility(kind: meme.kind) == .popular {
            // Undone: the original is shown again as it is.
            var b = base; b.role = .primary; b.order = 0; b.edit = nil
            if original != nil { b.sourceSHA256 = nil; b.sourceExt = nil; b.sourceCodecs = nil }
            new = b
        } else {
            // Undone, but the original is in an uncommon format: shown converted, as before the edit.
            new = try convertedAsset(meme, from: base, analyzer: analyzer)
        }
        return try saveMedia(new, for: meme, replacing: primary, original: original, keepOriginal: true, analyzer: analyzer)
    }
}
