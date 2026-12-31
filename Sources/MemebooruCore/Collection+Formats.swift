import Foundation

/// What to export: the displayed file, the kept original, or a conversion made just for this export.
public enum ExportChoice: Sendable, Equatable {
    case stored
    case original
    case format(MediaFormat)
}

extension Collection {
    /// The meme's files: what is shown (primary) and, when kept, the uncommon original it was made from.
    public func formats(of id: MemeID) throws -> (primary: Asset?, original: Asset?) {
        (try memes.primaryAsset(of: id), try memes.asset(of: id, role: .original))
    }

    /// Converts a meme stored only in an uncommon format to its popular format. The old file becomes the
    /// kept original (`keepOriginal`), or is dropped from the meme. Synced like any asset change.
    @discardableResult
    public func convertMeme(_ id: MemeID, keepOriginal: Bool, analyzer: MediaAnalyzer) throws -> Asset {
        guard let meme = try memes.get(id), meme.deletedAt == nil, let old = try memes.primaryAsset(of: id) else {
            throw CollectionError("This post is no longer available.")
        }
        guard old.compatibility(kind: meme.kind) == .uncommon else { throw CollectionError("already in a popular format") }
        let original = try memes.asset(of: id, role: .original)
        guard original == nil || original?.sha256 == old.sha256 else {
            throw CollectionError("This post already has a different original.")
        }
        try MediaStore.verify(media.url(sha256: old.sha256, ext: old.ext), sha256: old.sha256)
        let new = try convertedAsset(meme, from: old, analyzer: analyzer)
        return try saveMedia(new, for: meme, replacing: old, original: original, keepOriginal: keepOriginal, analyzer: analyzer)
    }

    func convertedAsset(_ meme: Meme, from base: Asset, analyzer: MediaAnalyzer) throws -> Asset {
        guard let target = FormatPolicy.popularTarget(kind: meme.kind, ext: base.ext, codecs: base.codecs) else {
            throw CollectionError("No compatible format is available for this original.")
        }
        let src = media.url(sha256: base.sha256, ext: base.ext)
        let converted = try analyzer.converter.convertToTemporary(src, kind: meme.kind, to: target,
                                                                  name: base.originalName.map { ($0 as NSString).deletingPathExtension } ?? "converted")
        defer { try? FileManager.default.removeItem(at: converted.deletingLastPathComponent()) }
        let info = analyzer.analyze(converted, kind: meme.kind)
        let stored = try media.put(converted, ext: target.ext, move: true)
        return Asset(memeID: meme.id, role: .primary, sha256: stored.sha256, ext: stored.ext,
                     mime: MediaType.detect(ext: stored.ext)?.mime ?? base.mime,
                     width: info.width, height: info.height, durationMs: info.durationMs, bytes: stored.bytes,
                     dhash: info.dhash, phash: info.phash, originalName: converted.lastPathComponent, codecs: info.codecs,
                     sourceSHA256: base.sha256, sourceExt: base.ext, sourceCodecs: base.codecs)
    }

    // Editing and conversion run outside the transaction. Never overwrite a newer edit or a deletion.
    func saveMedia(_ new: Asset, for meme: Meme, replacing primary: Asset, original: Asset?,
                   keepOriginal: Bool, analyzer: MediaAnalyzer) throws -> Asset {
        let id = meme.id
        let saved = try db.transaction {
            guard let current = try memes.get(id), current.deletedAt == nil, current.kind == meme.kind,
                  try memes.primaryAsset(of: id) == primary, try memes.asset(of: id, role: .original) == original else {
                throw CollectionError("This post changed during processing. Reopen the post and try again.")
            }
            if keepOriginal, original == nil {
                var o = primary
                o.role = .original
                o.order = 0
                try memes.putAsset(o)
            }
            return try memes.putAsset(new)
        }
        _ = try? analyzer.ensureThumbnail(for: media.url(sha256: new.sha256, ext: new.ext), sha256: new.sha256, kind: meme.kind, in: media)
        return saved
    }

    private func checkDestination(_ out: URL) throws {
        let dir = out.deletingLastPathComponent().resolvingSymlinksInPath()
        guard !dir.pathComponents.starts(with: url.resolvingSymlinksInPath().pathComponents),
              !dir.pathComponents.starts(with: mediaURL.resolvingSymlinksInPath().pathComponents) else {
            throw CollectionError("choose a destination outside the collection")
        }
    }

    public func exportFile(_ asset: Asset, to out: URL) throws {
        let source = media.url(sha256: asset.sha256, ext: asset.ext)
        try checkDestination(out)
        try MediaStore.writeAtomically(to: out) { temp in
            try FileManager.default.copyItem(at: source, to: temp)
            try MediaStore.verify(temp, sha256: asset.sha256)
        }
    }

    /// Writes the meme to `dest` (a file, or a folder to name it in). Conversions are made for the export
    /// only and never stored. Converting starts from the kept original when there is one (best quality).
    @discardableResult
    public func export(_ id: MemeID, as choice: ExportChoice, to dest: URL, analyzer: MediaAnalyzer? = nil) throws -> URL {
        guard let meme = try memes.get(id) else { throw CollectionError("no such meme") }
        let (primary, original) = try formats(of: id)
        func target(ext: String, name: String?) -> URL {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dest.path, isDirectory: &isDir), isDir.boolValue else {
                // A file path: its extension must say what's inside.
                return dest.pathExtension.lowercased() == ext ? dest : dest.deletingPathExtension().appendingPathExtension(ext)
            }
            let base = name.map { ($0 as NSString).deletingPathExtension }.flatMap { $0.isEmpty ? nil : $0 }
                ?? meme.textExact.map { String($0.prefix(40)) } ?? id.rawValue
            return dest.appendingPathComponent(MediaStore.fileName(base, ext: ext))
        }

        switch choice {
        case .stored, .original:
            guard let a = choice == .original ? original : primary else {
                throw CollectionError(choice == .original ? "no original kept for this meme" : "this meme has no file")
            }
            let out = target(ext: a.ext, name: a.originalName)
            try exportFile(a, to: out)
            return out
        case .format(let format):
            // A cropped / trimmed meme exports what it shows; otherwise the best-quality file is the start.
            let edited = primary?.edit != nil
            guard let source = edited ? primary : (original ?? primary) else { throw CollectionError("this meme has no file") }
            let out = target(ext: format.ext, name: primary?.originalName ?? source.originalName)
            // One of the stored files already is that format → a plain copy, no re-encode.
            if let same = (edited ? [primary] : [primary, original]).compactMap({ $0 }).first(where: { format.matches(ext: $0.ext, codecs: $0.codecs) }) {
                try exportFile(same, to: out)
                return out
            }
            guard let analyzer else { throw CollectionError("converting needs the media tools") }
            try checkDestination(out)
            let input = media.url(sha256: source.sha256, ext: source.ext)
            try MediaStore.verify(input, sha256: source.sha256)
            try analyzer.converter.convert(input, kind: meme.kind, to: format, dest: out)
            return out
        }
    }
}
