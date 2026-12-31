import Crypto
import Foundation

public struct StoredFile: Sendable, Equatable {
    public let sha256: String
    public let ext: String
    public let bytes: Int64
    public let url: URL
    public let wasNew: Bool
}

/// Content-addressed file store: `media/ab/abcdef….ext`. Same bytes ⇒ same path, dedup for free.
public struct MediaStore: Sendable {
    public let root: URL
    public let thumbs: URL

    public init(root: URL, thumbs: URL) { self.root = root; self.thumbs = thumbs }

    public static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func url(sha256: String, ext: String) -> URL {
        root.appendingPathComponent(String(sha256.prefix(2)), isDirectory: true)
            .appendingPathComponent("\(sha256).\(ext)")
    }

    public func thumbURL(sha256: String) -> URL {
        thumbs.appendingPathComponent("\(sha256).jpg")
    }

    public func exists(sha256: String, ext: String) -> Bool {
        FileManager.default.fileExists(atPath: url(sha256: sha256, ext: ext).path)
    }

    /// Publish only a finished file, preserving any previous export if writing fails.
    static func writeAtomically(to out: URL, write: (URL) throws -> Void) throws {
        let tmp = out.deletingLastPathComponent().appendingPathComponent(".\(UUID()).\(out.pathExtension)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try write(tmp)
        guard rename(tmp.path, out.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Copies (or moves) `source` into the store. Idempotent.
    public func put(_ source: URL, ext explicitExt: String? = nil, move: Bool = false) throws -> StoredFile {
        try put(source, ext: explicitExt, move: move, expectedSHA256: nil)
    }

    /// The stored file may become the only copy after a commit. Its name alone cannot prove it is intact.
    static func verify(_ file: URL, sha256 expected: String) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular, try sha256(of: file) == expected else {
            throw CollectionError("The contents of \(file.lastPathComponent) do not match the expected file.")
        }
    }

    func put(_ source: URL, ext explicitExt: String?, move: Bool = false, expectedSHA256: String?) throws -> StoredFile {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: source.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else {
            throw CollectionError("Expected a regular media file.")
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let sha = try Self.sha256(of: source)
        if let expectedSHA256, sha != expectedSHA256 {
            throw CollectionError("The staged file has changed since import. Check it before committing.")
        }
        let ext = Self.normalizeExt(explicitExt ?? source.pathExtension)
        let dest = url(sha256: sha, ext: ext)
        func duplicate() throws -> StoredFile {
            try Self.verify(dest, sha256: sha)
            if move, source.resolvingSymlinksInPath() != dest.resolvingSymlinksInPath() { try fm.removeItem(at: source) }
            return StoredFile(sha256: sha, ext: ext, bytes: size, url: dest, wasNew: false)
        }
        if fm.fileExists(atPath: dest.path) { return try duplicate() }
        let dir = dest.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // A cross-volume move can fail midway through a copy. Publish a verified sibling instead.
        let volume = try fm.attributesOfItem(atPath: dir.path)[.systemNumber] as? NSNumber
        let renameSource = move && volume != nil && volume == (attrs[.systemNumber] as? NSNumber)
        let incoming = renameSource ? source : dir.appendingPathComponent(".\(UUID()).part")
        defer { if !renameSource { try? fm.removeItem(at: incoming) } }
        if !renameSource {
            try fm.copyItem(at: source, to: incoming)
            try Self.verify(incoming, sha256: sha)
        }
        do {
            try fm.moveItem(at: incoming, to: dest)
        } catch {
            guard fm.fileExists(atPath: dest.path) else { throw error }
            return try duplicate()
        }
        if move, !renameSource { try fm.removeItem(at: source) }
        return StoredFile(sha256: sha, ext: ext, bytes: size, url: dest, wasNew: true)
    }

    public func put(data: Data, ext: String) throws -> StoredFile {
        let sha = Self.sha256(of: data)
        let ext = Self.normalizeExt(ext)
        let dest = url(sha256: sha, ext: ext)
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) {
            try Self.verify(dest, sha256: sha)
            return StoredFile(sha256: sha, ext: ext, bytes: Int64(data.count), url: dest, wasNew: false)
        }
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: dest, options: .atomic)
        return StoredFile(sha256: sha, ext: ext, bytes: Int64(data.count), url: dest, wasNew: true)
    }

    public func remove(sha256: String, ext: String) throws {
        let fm = FileManager.default
        let u = url(sha256: sha256, ext: ext)
        if fm.fileExists(atPath: u.path) { try fm.removeItem(at: u) }
        let t = thumbURL(sha256: sha256)
        if fm.fileExists(atPath: t.path) { try fm.removeItem(at: t) }
    }

    /// `base.ext`, `base` shortened at a character boundary so the name fits NAME_MAX (255 bytes).
    static func fileName(_ base: String, ext: String) -> String {
        let ext = ext.utf8.count < 255 ? ext : "bin"
        let budget = 255 - (ext.isEmpty ? 0 : ext.utf8.count + 1)
        var b = Substring(base.replacingOccurrences(of: "/", with: "_"))
        while b.utf8.count > budget { b = b.dropLast() }
        return ext.isEmpty ? String(b) : "\(b).\(ext)"
    }

    public static func normalizeExt(_ ext: String) -> String {
        let e = ext.lowercased()
        switch e {
        case "jpeg": return "jpg"
        case "": return "bin"
        default: return e
        }
    }
}
