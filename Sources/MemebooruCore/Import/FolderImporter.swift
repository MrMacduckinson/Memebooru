import Foundation

public struct ImportReport: Sendable {
    public var staged: [StagedItem] = []
    public var skipped: [(URL, String)] = []
    public init() {}
}

/// Drag a folder in: every supported file goes to staging with `source_unknown` + year.
public struct FolderImporter: Sendable {
    public let staging: StagingArea
    public init(staging: StagingArea) { self.staging = staging }

    public func importFiles(_ urls: [URL], source: String = "folder", progress: ((URL) -> Void)? = nil) throws -> ImportReport {
        var report = ImportReport()
        for url in urls {
            guard url.isFileURL else { report.skipped.append((url, "not a local file")); continue }
            let target = url.resolvingSymlinksInPath()
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: target.path),
                  let type = attrs[.type] as? FileAttributeType else {
                report.skipped.append((url, "not found")); continue
            }
            let files: [URL]
            switch type {
            case .typeDirectory:
                files = Self.walk(target) { report.skipped.append(($0, "Memebooru collection")) }
            case .typeRegular:
                files = [url]   // Keep the explicitly selected name, even for a link to a file.
            default:
                report.skipped.append((url, "not a regular file")); continue
            }
            for f in files {
                guard MediaType.detect(url: f) != nil else { report.skipped.append((f, "unsupported")); continue }
                progress?(f)
                do {
                    report.staged.append(try staging.add(file: f, source: source, extraTags: ["source_unknown"]))
                } catch { report.skipped.append((f, "\(error)")) }
            }
        }
        return report
    }

    private static func isCollection(_ dir: URL) -> Bool {
        dir.lastPathComponent.lowercased().hasSuffix(".memebooru") || Collection.exists(at: dir)
    }

    static func walk(_ dir: URL, skipCollection: (URL) -> Void = { _ in }) -> [URL] {
        guard !isCollection(dir) else { skipCollection(dir); return [] }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: Array(keys),
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [URL] = []
        for case let u as URL in e {
            guard let info = try? u.resourceValues(forKeys: keys), info.isSymbolicLink != true else { continue }
            if info.isDirectory == true, isCollection(u) {
                e.skipDescendants()
                skipCollection(u)
            } else if info.isRegularFile == true {
                out.append(u)
            }
        }
        return out.sorted { $0.path < $1.path }
    }
}
