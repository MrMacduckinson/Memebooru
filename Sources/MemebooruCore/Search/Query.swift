/// Parsed search line. Syntax:
///   `stalin child`      — all tags must be present (aliases resolve)
///   `-ussr`             — tag must be absent
///   `stal*`             — glob over tag names/aliases, any match
///   `"обед"`            — phrase over text_exact / text_verbatim / context (FTS5)
/// A bare word that is not a known tag falls back to full-text search.
public struct Query: Equatable, Sendable {
    public enum Term: Equatable, Sendable {
        case tag(String)      // normalized name or alias
        case glob(String)     // contains `*`
    }
    public var include: [Term] = []
    public var exclude: [Term] = []
    public var phrases: [String] = []

    public init() {}

    public var isEmpty: Bool { include.isEmpty && exclude.isEmpty && phrases.isEmpty }

    public static func parse(_ line: String) -> Query {
        // SQLite reads bound text up to a NUL: one inside a term would cut its FTS quoting short.
        let line = line.replacingOccurrences(of: "\0", with: " ")
        var q = Query()
        scan(line) { token, negate, quoted in
            if quoted {
                let phrase = token.trimmingCharacters(in: .whitespaces)
                if !phrase.isEmpty { q.phrases.append(phrase) }
            } else {
                let word = token.lowercased()
                let term: Term = word.contains("*") ? .glob(word) : .tag(word)
                if negate { q.exclude.append(term) } else { q.include.append(term) }
            }
        }
        return q
    }

    /// Keep the minus and everything outside the word under the caret.
    public struct Completion: Equatable, Sendable {
        public let prefix: String
        fileprivate let before: Substring
        fileprivate let after: Substring

        public func replacing(with name: String) -> (line: String, caret: String.Index) {
            let left = String(before) + name
            let line = left + (after.isEmpty ? " " : String(after))
            let rest = line.dropFirst(left.count).drop(while: { $0.isWhitespace || $0 == "\0" })
            return (line, rest.startIndex)
        }
    }

    public static func completion(in line: String, at caret: String.Index) -> Completion? {
        guard caret <= line.endIndex, let caret = caret.samePosition(in: line) else { return nil }
        var result: Completion?
        scan(line) { token, _, quoted in
            guard !quoted, token.startIndex < caret, caret <= token.endIndex,
                  !token.hasPrefix("-"), !token.contains("\""), !token.contains("*") else { return }
            result = Completion(prefix: token[..<caret].lowercased(),
                                before: line[..<token.startIndex], after: line[token.endIndex...])
        }
        return result
    }

    private static func scan(_ line: String, visit: (Substring, Bool, Bool) -> Void) {
        func separator(_ c: Character) -> Bool { c.isWhitespace || c == "\0" }
        var i = line.startIndex
        while i < line.endIndex {
            if separator(line[i]) { i = line.index(after: i); continue }
            let negate = line[i] == "-"
            if negate {
                i = line.index(after: i)
                guard i < line.endIndex, !separator(line[i]) else { continue }
            }
            let quoted = line[i] == "\""
            if quoted { i = line.index(after: i) }
            let start = i
            while i < line.endIndex, quoted ? line[i] != "\"" : !separator(line[i]) {
                i = line.index(after: i)
            }
            visit(line[start..<i], negate, quoted)
            if quoted, i < line.endIndex { i = line.index(after: i) }
        }
    }
}
