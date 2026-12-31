import Foundation

/// Pre-tokenized, lowercased fuzzy query reused across 100k+ candidate entries per search.
public struct PreparedFuzzyToken: Sendable {
    public let text: String
    public let asciiBytes: [UInt8]?
    public let chars: [Character]

    fileprivate init(lowerText: String) {
        self.text = lowerText
        if lowerText.unicodeScalars.allSatisfy({ $0.value < 0x80 }) {
            self.asciiBytes = Array(lowerText.utf8)
            self.chars = []
        } else {
            self.asciiBytes = nil
            self.chars = Array(lowerText)
        }
    }
}

public struct PreparedFuzzyQuery: Sendable {
    public let tokens: [PreparedFuzzyToken]

    fileprivate init(tokens: [PreparedFuzzyToken]) {
        self.tokens = tokens
    }
}

/// Offline fuzzy matching engine supporting exact/prefix/substring matches,
/// multi-word AND queries, subsequence matching, and Chinese Pinyin full/initials matching.
public enum FuzzyMatcher {
    private static let pinyinCacheLock = NSLock()
    private static var pinyinCache: [String: (full: String, initials: String)] = [:]
    private static let maxPinyinCacheEntries = 24_000

    /// Pre-tokenizes and lowercases a query string once so hot loops avoid repeated heap allocations.
    public static func prepare(_ query: String) -> PreparedFuzzyQuery? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
        guard !parts.isEmpty else { return nil }
        let tokens = parts.map { PreparedFuzzyToken(lowerText: String($0)) }
        return PreparedFuzzyQuery(tokens: tokens)
    }

    /// Generates lowercase Pinyin full string and syllable initials using CoreFoundation transforms.
    /// Pure ASCII strings skip the transform immediately for zero overhead.
    public static func pinyinKeys(for text: String) -> (full: String, initials: String) {
        if text.isEmpty || text.unicodeScalars.allSatisfy({ $0.value < 0x80 }) {
            return ("", "")
        }
        pinyinCacheLock.lock()
        if let cached = pinyinCache[text] {
            pinyinCacheLock.unlock()
            return cached
        }
        pinyinCacheLock.unlock()

        // Insert a space boundary between ASCII and non-ASCII scalars so CFStringTransform
        // keeps syllable initials separate (e.g. "2026项目计划" -> "2026 xiang mu ji hua").
        var spaced = ""
        spaced.reserveCapacity(text.count + 8)
        var prevIsASCII: Bool? = nil
        for scalar in text.unicodeScalars {
            let isASCII = scalar.value < 0x80
            if let prev = prevIsASCII, prev != isASCII {
                spaced.append(" ")
            }
            spaced.unicodeScalars.append(scalar)
            prevIsASCII = isASCII
        }

        let mutable = NSMutableString(string: spaced)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
        let transformed = (mutable as String).lowercased()

        var full = ""
        full.reserveCapacity(transformed.count)
        var initials = ""
        var prevKind: UInt8 = 0 // 0=sep, 1=digit, 2=letter

        for scalar in transformed.unicodeScalars {
            let isDigit = (0x30...0x39).contains(scalar.value)
            let isLetter = (0x61...0x7A).contains(scalar.value)
            if isDigit || isLetter {
                let kind: UInt8 = isDigit ? 1 : 2
                full.unicodeScalars.append(scalar)
                if kind != prevKind {
                    initials.unicodeScalars.append(scalar)
                    prevKind = kind
                }
            } else {
                prevKind = 0
            }
        }
        let result = (full, initials)
        pinyinCacheLock.lock()
        if pinyinCache.count >= maxPinyinCacheEntries {
            pinyinCache.removeAll(keepingCapacity: true)
        }
        pinyinCache[text] = result
        pinyinCacheLock.unlock()
        return result
    }

    /// Computes a relevance score for `query` against an item's `name`, `path`, and optional precomputed Pinyin keys.
    /// Returns `nil` when any space-separated query token fails to match.
    public static func score(
        query: String,
        name: String,
        path: String,
        pinyinFull: String = "",
        pinyinInitials: String = "",
        pathPinyinFull: String = "",
        pathPinyinInitials: String = ""
    ) -> Int? {
        guard let prepared = prepare(query) else { return nil }
        return score(
            prepared: prepared,
            name: name,
            path: path,
            pinyinFull: pinyinFull,
            pinyinInitials: pinyinInitials,
            pathPinyinFull: pathPinyinFull,
            pathPinyinInitials: pathPinyinInitials
        )
    }

    /// Fast overload reusing a pre-tokenized `PreparedFuzzyQuery` with zero-allocation ASCII subsequence matching.
    public static func score(
        prepared: PreparedFuzzyQuery,
        name: String,
        path: String,
        pinyinFull: String = "",
        pinyinInitials: String = "",
        pathPinyinFull: String = "",
        pathPinyinInitials: String = ""
    ) -> Int? {
        let lname = name.lowercased()
        let lpath = path.lowercased()
        var total = 0

        for tok in prepared.tokens {
            let text = tok.text
            if lname == text {
                total += 1000
            } else if lname.hasPrefix(text) {
                total += 520
            } else if lname.contains(text) {
                total += 320
            } else if !pinyinInitials.isEmpty && pinyinInitials.hasPrefix(text) {
                total += 290
            } else if !pinyinFull.isEmpty && pinyinFull.hasPrefix(text) {
                total += 270
            } else if !pinyinInitials.isEmpty && pinyinInitials.contains(text) {
                total += 230
            } else if !pinyinFull.isEmpty && pinyinFull.contains(text) {
                total += 210
            } else if lpath.contains(text) {
                total += 180
            } else if !pathPinyinInitials.isEmpty && pathPinyinInitials.contains(text) {
                total += 155
            } else if !pathPinyinFull.isEmpty && pathPinyinFull.contains(text) {
                total += 145
            } else if let bonus = subsequenceScore(token: tok, target: lname) {
                total += 120 + bonus
            } else if text.count >= 2 && !pinyinInitials.isEmpty,
                      let bonus = subsequenceScore(token: tok, target: pinyinInitials) {
                total += 90 + bonus / 2
            } else if text.count >= 2,
                      let bonus = subsequenceScore(token: tok, target: lpath) {
                total += 60 + bonus / 2
            } else {
                return nil
            }
        }

        return total - min(30, lname.count / 3)
    }

    private static func subsequenceScore(token: PreparedFuzzyToken, target: String) -> Int? {
        if let qBytes = token.asciiBytes {
            return subsequenceScoreASCII(queryBytes: qBytes, target: target)
        }
        let q = token.chars
        let t = Array(target)
        guard !q.isEmpty, q.count <= t.count else { return nil }

        var qi = 0
        var consecutive = 0
        var boundaryHits = 0
        var firstMatch = -1
        var lastMatch = -1
        var prevMatch = -2

        for (ti, ch) in t.enumerated() {
            if ch == q[qi] {
                if firstMatch == -1 { firstMatch = ti }
                lastMatch = ti
                if ti == prevMatch + 1 {
                    consecutive += 1
                }
                if ti == 0 || isWordBoundary(t[ti - 1]) {
                    boundaryHits += 1
                }
                prevMatch = ti
                qi += 1
                if qi == q.count {
                    let spread = max(0, (lastMatch - firstMatch + 1) - q.count)
                    return max(1, consecutive * 12 + boundaryHits * 10 - min(40, spread / 2))
                }
            }
        }
        return nil
    }

    private static func subsequenceScoreASCII(queryBytes: [UInt8], target: String) -> Int? {
        let qCount = queryBytes.count
        guard qCount > 0 else { return nil }
        var targetCopy = target
        return targetCopy.withUTF8 { tBuf in
            let tCount = tBuf.count
            guard qCount <= tCount else { return nil }

            var qi = 0
            var consecutive = 0
            var boundaryHits = 0
            var firstMatch = -1
            var lastMatch = -1
            var prevMatch = -2
            var prevByte: UInt8 = 0

            for ti in 0..<tCount {
                var b = tBuf[ti]
                if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
                if b == queryBytes[qi] {
                    if firstMatch == -1 { firstMatch = ti }
                    lastMatch = ti
                    if ti == prevMatch + 1 {
                        consecutive += 1
                    }
                    if ti == 0 || isWordBoundaryASCII(prevByte) {
                        boundaryHits += 1
                    }
                    prevMatch = ti
                    qi &+= 1
                    if qi == qCount {
                        let spread = max(0, (lastMatch - firstMatch + 1) - qCount)
                        return max(1, consecutive * 12 + boundaryHits * 10 - min(40, spread / 2))
                    }
                }
                prevByte = b
            }
            return nil
        }
    }

    private static func isWordBoundaryASCII(_ byte: UInt8) -> Bool {
        byte == 0x2F || byte == 0x5F || byte == 0x2D || byte == 0x2E || byte == 0x20 || byte == 0x28 || byte == 0x5B
    }

    private static func isWordBoundary(_ ch: Character) -> Bool {
        ch == "/" || ch == "_" || ch == "-" || ch == "." || ch == " " || ch == "(" || ch == "["
    }
}
