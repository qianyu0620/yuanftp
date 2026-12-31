import Foundation

public struct EncodingDetectionResult: Sendable {
    public let encoding: RemoteEncodingOption
    public let isTentativeASCII: Bool
    public let confidence: Double

    public init(encoding: RemoteEncodingOption, isTentativeASCII: Bool, confidence: Double) {
        self.encoding = encoding
        self.isTentativeASCII = isTentativeASCII
        self.confidence = confidence
    }
}

public enum EncodingDetector {
    /// Detects encoding from raw directory listing bytes (or concatenated filename bytes).
    /// Checks strict UTF-8 first, then scores GB18030/GBK, Big5, Shift-JIS, EUC-KR, Windows-1252.
    public static func detect(bytes: Data, serverClaimsUTF8: Bool = false) -> EncodingDetectionResult {
        guard !bytes.isEmpty else {
            return EncodingDetectionResult(encoding: .utf8, isTentativeASCII: true, confidence: 0.0)
        }

        let hasNonASCII = bytes.contains { $0 >= 0x80 }
        if !hasNonASCII {
            return EncodingDetectionResult(encoding: .utf8, isTentativeASCII: true, confidence: 0.0)
        }

        // Strict UTF-8 validation: must decode cleanly with zero replacement chars and valid CJK/multibyte structure.
        // Guard against short GBK/GB18030 strings (e.g. "欧露" = C5 B7 C2 B6 -> "ŷ¶", "郑炉" = D6 A3 C2 AF -> "֣¯")
        // that accidentally form valid 2-byte UTF-8 symbol/combining sequences with zero 3/4-byte scalars,
        // without misclassifying genuine UTF-8 symbols ("©", "×", "±") or coherent Cyrillic/Greek words.
        if isValidStrictUTF8(bytes) {
            let isLikelyTwoByteGBKCollision = Self.looksLikeTwoByteGBKCollisionInUTF8(bytes) && scoreGB18030(bytes) >= 0.80
            if !isLikelyTwoByteGBKCollision {
                return EncodingDetectionResult(
                    encoding: .utf8,
                    isTentativeASCII: false,
                    confidence: serverClaimsUTF8 ? 1.0 : 0.96
                )
            }
        }

        // Not valid UTF-8 — do NOT blindly trust FEAT/OPTS UTF8 ON!
        // Evaluate East Asian & legacy single-byte encodings.
        let candidates: [(RemoteEncodingOption, Double)] = [
            (.gb18030, scoreGB18030(bytes)),
            (.big5, scoreBig5(bytes)),
            (.shiftJIS, scoreShiftJIS(bytes)),
            (.eucKR, scoreEUCKR(bytes))
        ]

        if let best = candidates.max(by: { lhs, rhs in
            if abs(lhs.1 - rhs.1) < 0.001 {
                // Tie-break prefers GB18030 > Big5 > Shift-JIS > EUC-KR for Chinese enterprise FTP servers.
                return priority(lhs.0) < priority(rhs.0)
            }
            return lhs.1 < rhs.1
        }), best.1 > 0.2 {
            return EncodingDetectionResult(encoding: best.0, isTentativeASCII: false, confidence: min(0.95, best.1))
        }

        return EncodingDetectionResult(encoding: .windows1252, isTentativeASCII: false, confidence: 0.4)
    }

    /// Detects whether a strictly valid UTF-8 byte sequence is actually a short 2-byte GBK collision
    /// (e.g. "欧露" = C5 B7 C2 B6 -> "ŷ¶", "郑炉" = D6 A3 C2 AF -> "֣¯") rather than legitimate UTF-8
    /// symbols ("©2026", "1920×1080", "±0.5mm") or coherent same-script words ("Привет", "Αθήνα", "résumé").
    private static func looksLikeTwoByteGBKCollisionInUTF8(_ bytes: Data) -> Bool {
        guard let utf8 = String(data: bytes, encoding: .utf8) else { return false }
        var prevScalar: Unicode.Scalar? = nil
        var runScript: UInt8 = 0 // 0=none, 1=latin, 2=greek, 3=cyrillic, 4=hebrew, 5=arabic, 6=other/symbol
        var runLength = 0
        var runHasMixedScriptOrSymbol = false
        var runHasSuspicious = false

        func classify(_ s: Unicode.Scalar) -> (script: UInt8, suspicious: Bool, isCombining: Bool) {
            let v = s.value
            let cat = s.properties.generalCategory
            if cat == .nonspacingMark || cat == .spacingMark || cat == .enclosingMark {
                return (6, true, true)
            }
            if (0x0080...0x009F).contains(v) {
                return (6, true, false)
            }
            if (0x00C0...0x024F).contains(v) && v != 0x00D7 && v != 0x00F7 {
                return (1, false, false)
            }
            if (0x0370...0x03FF).contains(v) {
                return (2, true, false)
            }
            if (0x0400...0x052F).contains(v) {
                return (3, true, false)
            }
            if (0x05D0...0x05EA).contains(v) {
                return (4, true, false)
            }
            if (0x0600...0x06FF).contains(v) {
                return (5, true, false)
            }
            if (0x0080...0x00BF).contains(v) || v == 0x00D7 || v == 0x00F7 || (0x02B0...0x07FF).contains(v) {
                return (6, true, false)
            }
            return (0, false, false)
        }

        for scalar in utf8.unicodeScalars {
            let v = scalar.value
            if v >= 0x0800 {
                return false
            }
            if v < 0x80 {
                if runLength >= 2 && runHasSuspicious && runHasMixedScriptOrSymbol {
                    return true
                }
                runScript = 0
                runLength = 0
                runHasMixedScriptOrSymbol = false
                runHasSuspicious = false
                prevScalar = scalar
                continue
            }
            if (0x0080...0x009F).contains(v) {
                return true
            }
            let info = classify(scalar)
            if info.isCombining {
                guard let prev = prevScalar, prev.properties.isAlphabetic else {
                    return true
                }
                let pv = prev.value
                if (0x0591...0x05C7).contains(v) {
                    // Hebrew combining mark must follow a Hebrew letter
                    if !(0x05D0...0x05F4).contains(pv) { return true }
                } else if (0x0610...0x065F).contains(v) {
                    // Arabic combining mark must follow an Arabic letter
                    if !(0x0600...0x06FF).contains(pv) { return true }
                }
            }
            if runLength == 0 {
                runScript = info.script
                runLength = 1
                runHasMixedScriptOrSymbol = (info.script == 6)
                runHasSuspicious = info.suspicious
            } else {
                runLength += 1
                if info.suspicious { runHasSuspicious = true }
                if info.script != runScript || info.script == 6 {
                    runHasMixedScriptOrSymbol = true
                }
            }
            prevScalar = scalar
        }
        return runLength >= 2 && runHasSuspicious && runHasMixedScriptOrSymbol
    }

    /// Decodes raw bytes using the selected encoding option, falling back gracefully.
    public static func decode(_ bytes: Data, using option: RemoteEncodingOption) -> String {
        if bytes.isEmpty { return "" }
        let enc = option.stringEncoding
        if let s = String(data: bytes, encoding: enc) {
            return s.precomposedStringWithCanonicalMapping
        }
        if let utf8 = String(data: bytes, encoding: .utf8) {
            return utf8.precomposedStringWithCanonicalMapping
        }
        if let gb = String(data: bytes, encoding: RemoteEncodingOption.gb18030.stringEncoding) {
            return gb.precomposedStringWithCanonicalMapping
        }
        return (String(data: bytes, encoding: .isoLatin1) ?? "").precomposedStringWithCanonicalMapping
    }

    /// Encodes outgoing upload filenames strictly as standard UTF-8 (NFC).
    public static func encodeUploadFilenameUTF8(_ filename: String) -> Data {
        filename.precomposedStringWithCanonicalMapping.data(using: .utf8) ?? Data()
    }

    /// Encodes an outgoing remote filename/folder name using the selected server charset (NFC normalized).
    public static func encodeRemoteFilename(_ filename: String, encoding: RemoteEncodingOption) -> Data {
        let nfc = filename.precomposedStringWithCanonicalMapping
        if encoding == .utf8 || encoding == .auto {
            return nfc.data(using: .utf8) ?? Data()
        }
        return nfc.data(using: encoding.stringEncoding) ?? (nfc.data(using: .utf8) ?? Data())
    }

    /// Returns true when a single filename entry's raw bytes are almost certainly valid UTF-8
    /// (used for mixed GBK + UTF-8 FTP directories where older files are GBK and newer uploads are UTF-8).
    public static func isConfidentSingleEntryUTF8(_ data: Data) -> Bool {
        guard data.contains(where: { $0 >= 0x80 }) else { return false }
        guard isValidStrictUTF8(data), let decoded = String(data: data, encoding: .utf8) else {
            return false
        }
        var twoByteCount = 0
        var scriptCount = 0
        for scalar in decoded.unicodeScalars {
            let v = scalar.value
            if v == 0xFFFD || (0xE000...0xF8FF).contains(v) || v < 0x20 || (0x7F...0x9F).contains(v) || (0x0300...0x06FF).contains(v) {
                return false
            }
            if (0x0080...0x07FF).contains(v) {
                twoByteCount += 1
            } else if (0x4E00...0x9FFF).contains(v) ||
                (0x3400...0x4DBF).contains(v) ||
                (0x3040...0x30FF).contains(v) ||
                (0xAC00...0xD7AF).contains(v) ||
                (0x3000...0x303F).contains(v) ||
                (0xFF00...0xFFEF).contains(v) ||
                (0x2010...0x2027).contains(v) ||
                (0x2600...0x27BF).contains(v) ||
                v >= 0x10000 {
                scriptCount += 1
            }
        }
        return scriptCount >= 1 && (twoByteCount == 0 || scriptCount >= twoByteCount * 2)
    }

    /// Decodes a single FTP control-channel reply line that may mix legacy (e.g. GBK/GB18030)
    /// and UTF-8 path segments on the same line (e.g. `550 /<GBK folder>/<UTF-8 file>: Permission denied.`).
    public static func decodeMixedLine(_ bytes: Data, fallback: RemoteEncodingOption) -> String {
        if bytes.isEmpty { return "" }
        if !bytes.contains(where: { $0 >= 0x80 }) {
            return String(decoding: bytes, as: UTF8.self)
        }
        if isValidStrictUTF8(bytes), let utf8 = String(data: bytes, encoding: .utf8) {
            return utf8.precomposedStringWithCanonicalMapping
        }

        // Only match ASCII structural delimiters strictly below 0x40 so we never split a trailing
        // multibyte byte such as 0x5C ('\') in GBK/GB18030, Big5, or Shift-JIS.
        func isStructuralDelimiter(_ b: UInt8) -> Bool {
            switch b {
            case 0x2F, 0x22, 0x27, 0x3A, 0x09, 0x0D, 0x0A: // '/', '"', '\'', ':', '\t', '\r', '\n'
                return true
            default:
                return false
            }
        }

        func effectiveFallback(for segment: Data) -> RemoteEncodingOption {
            if fallback == .utf8 || fallback == .auto {
                return detect(bytes: segment).encoding
            }
            return fallback
        }

        func decodeToken(_ token: Data) -> String {
            if token.isEmpty { return "" }
            if !token.contains(where: { $0 >= 0x80 }) {
                return String(decoding: token, as: UTF8.self)
            }
            if isConfidentSingleEntryUTF8(token) {
                return decode(token, using: .utf8)
            }
            return decode(token, using: effectiveFallback(for: token))
        }

        var output = ""
        var segStart = bytes.startIndex
        var idx = bytes.startIndex
        let end = bytes.endIndex

        func flushSegment(_ segEnd: Data.Index) {
            guard segStart < segEnd else { return }
            let seg = Data(bytes[segStart..<segEnd])
            if !seg.contains(where: { $0 >= 0x80 }) {
                output.append(String(decoding: seg, as: UTF8.self))
            } else if isConfidentSingleEntryUTF8(seg) {
                output.append(decode(seg, using: .utf8))
            } else if seg.contains(0x20) {
                var tokStart = seg.startIndex
                var j = seg.startIndex
                while j < seg.endIndex {
                    if seg[j] == 0x20 {
                        if tokStart < j {
                            output.append(decodeToken(Data(seg[tokStart..<j])))
                        }
                        output.append(" ")
                        tokStart = seg.index(after: j)
                    }
                    j = seg.index(after: j)
                }
                if tokStart < seg.endIndex {
                    output.append(decodeToken(Data(seg[tokStart..<seg.endIndex])))
                }
            } else {
                output.append(decodeToken(seg))
            }
        }

        while idx < end {
            let b = bytes[idx]
            if isStructuralDelimiter(b) {
                flushSegment(idx)
                output.unicodeScalars.append(UnicodeScalar(b))
                idx = bytes.index(after: idx)
                segStart = idx
            } else {
                idx = bytes.index(after: idx)
            }
        }
        flushSegment(end)
        return output
    }

    // MARK: - Validators & Scorers

    private static func priority(_ option: RemoteEncodingOption) -> Int {
        switch option {
        case .gb18030: return 4
        case .big5: return 3
        case .shiftJIS: return 2
        case .eucKR: return 1
        default: return 0
        }
    }

    /// Strict RFC 3629 UTF-8 byte sequence check rejecting overlongs, surrogates, and isolated high bytes.
    public static func isValidStrictUTF8(_ data: Data) -> Bool {
        var i = data.startIndex
        let end = data.endIndex
        var multibyteCount = 0
        while i < end {
            let b0 = data[i]
            if b0 < 0x80 {
                i = data.index(after: i)
            } else if (b0 & 0xE0) == 0xC0 {
                // 2-byte sequence
                guard b0 >= 0xC2 else { return false }
                let i1 = data.index(after: i)
                guard i1 < end, (data[i1] & 0xC0) == 0x80 else { return false }
                multibyteCount += 1
                i = data.index(after: i1)
            } else if (b0 & 0xF0) == 0xE0 {
                // 3-byte sequence
                let i1 = data.index(after: i)
                guard i1 < end else { return false }
                let i2 = data.index(after: i1)
                guard i2 < end else { return false }
                let b1 = data[i1], b2 = data[i2]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                if b0 == 0xE0 && b1 < 0xA0 { return false } // overlong
                if b0 == 0xED && b1 >= 0xA0 { return false } // UTF-16 surrogate
                multibyteCount += 1
                i = data.index(after: i2)
            } else if (b0 & 0xF8) == 0xF0 {
                // 4-byte sequence
                guard b0 <= 0xF4 else { return false }
                let i1 = data.index(after: i)
                guard i1 < end else { return false }
                let i2 = data.index(after: i1)
                guard i2 < end else { return false }
                let i3 = data.index(after: i2)
                guard i3 < end else { return false }
                let b1 = data[i1], b2 = data[i2], b3 = data[i3]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                if b0 == 0xF0 && b1 < 0x90 { return false } // overlong
                if b0 == 0xF4 && b1 > 0x8F { return false } // > U+10FFFF
                multibyteCount += 1
                i = data.index(after: i3)
            } else {
                return false
            }
        }
        return multibyteCount > 0
    }

    private static func scoreGB18030(_ data: Data) -> Double {
        var idx = data.startIndex
        let end = data.endIndex
        var validPairs = 0
        var invalidBytes = 0
        var gb2312Level1Bonus = 0

        while idx < end {
            let b0 = data[idx]
            if b0 < 0x80 {
                idx = data.index(after: idx)
                continue
            }
            let nextIdx = data.index(after: idx)
            guard nextIdx < end else {
                invalidBytes += 1
                break
            }
            let b1 = data[nextIdx]
            // Valid GBK/GB18030 2-byte sequence
            if (0x81...0xFE).contains(b0) && ((0x40...0x7E).contains(b1) || (0x80...0xFE).contains(b1)) {
                validPairs += 1
                // Strong bonus for common GB2312 Level-1 Hanzi (B0-D7, A1-FE) & full-width punctuation (A1-A9, A1-FE)
                if (0xB0...0xD7).contains(b0) && (0xA1...0xFE).contains(b1) {
                    gb2312Level1Bonus += 2
                } else if (0xA1...0xA9).contains(b0) && (0xA1...0xFE).contains(b1) {
                    gb2312Level1Bonus += 1
                } else if (0xD8...0xF7).contains(b0) && (0xA1...0xFE).contains(b1) {
                    gb2312Level1Bonus += 1
                }
                idx = data.index(after: nextIdx)
            } else {
                invalidBytes += 1
                idx = nextIdx
            }
        }
        return computeDecodedQuality(data: data, option: .gb18030, validPairs: validPairs, invalidBytes: invalidBytes, bonus: Double(gb2312Level1Bonus))
    }

    private static func scoreBig5(_ data: Data) -> Double {
        var idx = data.startIndex
        let end = data.endIndex
        var validPairs = 0
        var invalidBytes = 0
        var commonBonus = 0

        while idx < end {
            let b0 = data[idx]
            if b0 < 0x80 {
                idx = data.index(after: idx)
                continue
            }
            let nextIdx = data.index(after: idx)
            guard nextIdx < end else {
                invalidBytes += 1
                break
            }
            let b1 = data[nextIdx]
            if (0xA1...0xF9).contains(b0) && ((0x40...0x7E).contains(b1) || (0xA1...0xFE).contains(b1)) {
                validPairs += 1
                if (0xA4...0xC6).contains(b0) && (0x40...0xFE).contains(b1) {
                    commonBonus += 1
                }
                idx = data.index(after: nextIdx)
            } else {
                invalidBytes += 1
                idx = nextIdx
            }
        }
        return computeDecodedQuality(data: data, option: .big5, validPairs: validPairs, invalidBytes: invalidBytes, bonus: Double(commonBonus) * 0.5)
    }

    private static func scoreShiftJIS(_ data: Data) -> Double {
        var idx = data.startIndex
        let end = data.endIndex
        var validPairs = 0
        var invalidBytes = 0
        var kanaBonus = 0

        while idx < end {
            let b0 = data[idx]
            if b0 < 0x80 {
                idx = data.index(after: idx)
                continue
            }
            if (0xA1...0xDF).contains(b0) {
                // half-width katakana
                validPairs += 1
                idx = data.index(after: idx)
                continue
            }
            let nextIdx = data.index(after: idx)
            guard nextIdx < end else {
                invalidBytes += 1
                break
            }
            let b1 = data[nextIdx]
            if ((0x81...0x9F).contains(b0) || (0xE0...0xFC).contains(b0)) &&
                ((0x40...0x7E).contains(b1) || (0x80...0xFC).contains(b1)) {
                validPairs += 1
                if b0 == 0x82 && (0x9F...0xF1).contains(b1) { kanaBonus += 3 } // Hiragana
                if b0 == 0x83 && (0x40...0x96).contains(b1) { kanaBonus += 3 } // Katakana
                idx = data.index(after: nextIdx)
            } else {
                invalidBytes += 1
                idx = nextIdx
            }
        }
        return computeDecodedQuality(data: data, option: .shiftJIS, validPairs: validPairs, invalidBytes: invalidBytes, bonus: Double(kanaBonus))
    }

    private static func scoreEUCKR(_ data: Data) -> Double {
        var idx = data.startIndex
        let end = data.endIndex
        var validPairs = 0
        var invalidBytes = 0
        var hangulBonus = 0

        while idx < end {
            let b0 = data[idx]
            if b0 < 0x80 {
                idx = data.index(after: idx)
                continue
            }
            let nextIdx = data.index(after: idx)
            guard nextIdx < end else {
                invalidBytes += 1
                break
            }
            let b1 = data[nextIdx]
            if (0xA1...0xFE).contains(b0) && (0xA1...0xFE).contains(b1) {
                validPairs += 1
                if (0xB0...0xC8).contains(b0) { hangulBonus += 2 }
                idx = data.index(after: nextIdx)
            } else {
                invalidBytes += 1
                idx = nextIdx
            }
        }
        return computeDecodedQuality(data: data, option: .eucKR, validPairs: validPairs, invalidBytes: invalidBytes, bonus: Double(hangulBonus))
    }

    private static func computeDecodedQuality(
        data: Data,
        option: RemoteEncodingOption,
        validPairs: Int,
        invalidBytes: Int,
        bonus: Double
    ) -> Double {
        guard validPairs > 0 else { return 0.0 }
        guard let decoded = String(data: data, encoding: option.stringEncoding) else { return 0.0 }

        var nonASCII = 0
        var goodChars = 0
        var badChars = 0
        var kanaCount = 0
        var hangulCount = 0
        var cjkUnifiedCount = 0

        for scalar in decoded.unicodeScalars {
            let v = scalar.value
            if v < 0x80 { continue }
            nonASCII += 1
            if (0x4E00...0x9FFF).contains(v) {
                goodChars += 1
                cjkUnifiedCount += 1
            } else if (0x3040...0x30FF).contains(v) {
                goodChars += 1
                kanaCount += 1
            } else if (0xAC00...0xD7AF).contains(v) {
                goodChars += 1
                hangulCount += 1
            } else if (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v) {
                goodChars += 1
            } else if v == 0xFFFD || (0xE000...0xF8FF).contains(v) || v < 0xA0 {
                badChars += 3
            } else if (0x3400...0x4DBF).contains(v) {
                // CJK Ext A — rarer
                goodChars += 1
            } else {
                badChars += 1
            }
        }

        if nonASCII == 0 { return 0.0 }
        let ratio = Double(validPairs) / Double(validPairs + invalidBytes)
        let charScore = Double(goodChars - badChars) / Double(nonASCII)
        let scriptBoost: Double
        if option == .shiftJIS && kanaCount > 0 {
            scriptBoost = 0.25
        } else if option == .eucKR && hangulCount > 0 {
            // Only give full Hangul boost when there are no mixed Hanja/rare chars;
            // short GB2312 strings can accidentally overlap EUC-KR Hangul byte ranges (0xB0-0xC8).
            let hangulRatio = Double(hangulCount) / Double(max(1, nonASCII))
            scriptBoost = hangulRatio >= 0.99 ? 0.16 : 0.08
        } else if option == .gb18030 && cjkUnifiedCount > 0 {
            // Strongly favor valid GB2312 Level-1/Level-2 Hanzi sequences (0xB0-0xD7).
            scriptBoost = min(0.28, bonus / Double(max(1, validPairs * 4)))
        } else if option == .big5 && cjkUnifiedCount > 0 {
            scriptBoost = min(0.14, bonus / Double(max(1, validPairs * 5)))
        } else {
            scriptBoost = 0.0
        }

        return max(0.0, ratio * 0.55 + charScore * 0.35 + scriptBoost)
    }
}
