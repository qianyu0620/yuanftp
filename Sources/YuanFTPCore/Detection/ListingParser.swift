import Foundation

public struct RawParsedEntry: Sendable {
    public let rawNameBytes: Data
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let symlinkTargetBytes: Data?
    public let size: Int64
    /// True UTC timestamp if format provides UTC (MLSD / EPLF), otherwise nil.
    public let utcModifiedAt: Date?
    /// Naive wall-clock date parsed in UTC for LIST formats without explicit timezone.
    public let naiveModifiedAt: Date?
    public let permissions: String?
    public let owner: String?
}

public struct ParsedListingOutput: Sendable {
    public let items: [RemoteItem]
    public let format: ListingFormat
    public let encodingDetection: EncodingDetectionResult
    public let activeEncoding: RemoteEncodingOption
    public let rawListingSample: String
}

public enum ListingParser {
    /// Parses raw FTP/MLSD/LIST bytes while preserving each item's exact `rawNameBytes`
    /// and automatically detecting encoding + listing dialect.
    public static func parse(
        rawData: Data,
        currentPath: String,
        isMLSD: Bool,
        encodingOverride: RemoteEncodingOption = .auto,
        serverClaimsUTF8: Bool = false,
        timezoneOffsetSeconds: Int? = nil,
        referenceDate: Date = Date()
    ) -> ParsedListingOutput {
        let lines = splitRawLines(rawData)
        var rawEntries: [RawParsedEntry] = []
        var detectedFormat: ListingFormat = isMLSD ? .mlsd : .unknown
        var combinedNameBytes = Data()

        for line in lines where !line.isEmpty {
            if isMLSD, let entry = parseMLSDLine(line) {
                if !shouldIgnoreEntryName(entry.rawNameBytes) {
                    rawEntries.append(entry)
                    combinedNameBytes.append(entry.rawNameBytes)
                }
                detectedFormat = .mlsd
                continue
            }

            if let entry = parseEPLFLine(line) {
                if !shouldIgnoreEntryName(entry.rawNameBytes) {
                    rawEntries.append(entry)
                    combinedNameBytes.append(entry.rawNameBytes)
                }
                if detectedFormat == .unknown { detectedFormat = .eplf }
                continue
            }

            if let entry = parseWindowsDOSLine(line) {
                if !shouldIgnoreEntryName(entry.rawNameBytes) {
                    rawEntries.append(entry)
                    combinedNameBytes.append(entry.rawNameBytes)
                }
                if detectedFormat == .unknown { detectedFormat = .windowsDOS }
                continue
            }

            if let entry = parseHuaweiVRPLine(line, referenceDate: referenceDate) {
                if !shouldIgnoreEntryName(entry.rawNameBytes) {
                    rawEntries.append(entry)
                    combinedNameBytes.append(entry.rawNameBytes)
                }
                if detectedFormat == .unknown { detectedFormat = .huaweiVRP }
                continue
            }

            if let entry = parseUnixLine(line, referenceDate: referenceDate) {
                if !shouldIgnoreEntryName(entry.rawNameBytes) {
                    rawEntries.append(entry)
                    combinedNameBytes.append(entry.rawNameBytes)
                }
                if detectedFormat == .unknown { detectedFormat = .unix }
                continue
            }

            // If caller declared MLSD but server returned non-MLSD lines, fallback cleanly.
            if !isMLSD, let entry = parseMLSDLine(line) {
                if !shouldIgnoreEntryName(entry.rawNameBytes) {
                    rawEntries.append(entry)
                    combinedNameBytes.append(entry.rawNameBytes)
                }
                if detectedFormat == .unknown { detectedFormat = .mlsd }
            }
        }

        // Detect encoding primarily on filename bytes (fallback to full buffer if needed).
        let detection = EncodingDetector.detect(
            bytes: combinedNameBytes.isEmpty ? rawData : combinedNameBytes,
            serverClaimsUTF8: serverClaimsUTF8
        )
        let activeEncoding = (encodingOverride == .auto) ? detection.encoding : encodingOverride

        let effectiveTZOffset = timezoneOffsetSeconds ?? TimeZone.current.secondsFromGMT(for: referenceDate)

        var items: [RemoteItem] = []
        items.reserveCapacity(rawEntries.count)
        for entry in rawEntries {
            let entryEncoding: RemoteEncodingOption
            if encodingOverride == .auto && activeEncoding != .utf8 && EncodingDetector.isConfidentSingleEntryUTF8(entry.rawNameBytes) {
                entryEncoding = .utf8
            } else {
                entryEncoding = activeEncoding
            }
            let decodedName = EncodingDetector.decode(entry.rawNameBytes, using: entryEncoding)
            let trimmedName = decodedName
            guard !trimmedName.isEmpty, trimmedName != ".", trimmedName != ".." else { continue }
            let childPath = joinRemotePath(currentPath, child: trimmedName)
            let finalDate: Date?
            if let utc = entry.utcModifiedAt {
                finalDate = utc
            } else {
                finalDate = TimeCalibrator.applyServerOffset(entry.naiveModifiedAt, offsetSeconds: effectiveTZOffset)
            }
            let symlinkTarget = entry.symlinkTargetBytes.map { EncodingDetector.decode($0, using: entryEncoding) }

            items.append(
                RemoteItem(
                    name: trimmedName,
                    rawNameBytes: entry.rawNameBytes,
                    path: childPath,
                    isDirectory: entry.isDirectory,
                    isSymlink: entry.isSymlink,
                    symlinkTarget: symlinkTarget,
                    size: entry.size,
                    modifiedAt: finalDate,
                    permissions: entry.permissions,
                    owner: entry.owner
                )
            )
        }

        // Sort: directories first, then alphabetical (case-insensitive)
        items.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let sample = EncodingDetector.decode(Data(rawData.prefix(4096)), using: activeEncoding)
        return ParsedListingOutput(
            items: items,
            format: detectedFormat,
            encodingDetection: detection,
            activeEncoding: activeEncoding,
            rawListingSample: sample
        )
    }

    public static func joinRemotePath(_ base: String, child: String) -> String {
        let cleanBase = base.isEmpty ? "/" : base
        let cleanChild = child.hasPrefix("/") ? String(child.dropFirst()) : child
        if cleanBase == "/" {
            return "/" + cleanChild
        }
        return (cleanBase.hasSuffix("/") ? cleanBase : cleanBase + "/") + cleanChild
    }

    public static func normalizeRemotePath(_ path: String) -> String {
        let utf8 = path.utf8
        if utf8.isEmpty { return "/" }
        if let first = utf8.first, first == 0x2F {
            if utf8.count == 1 { return "/" }
            var clean = true
            var prevSlash = false
            for b in utf8 {
                if b == 0x0A || b == 0x0D { clean = false; break }
                if b == 0x2F {
                    if prevSlash { clean = false; break }
                    prevSlash = true
                } else {
                    prevSlash = false
                }
            }
            if clean && !prevSlash {
                return path
            }
        }
        if path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "/"
        }
        var p = path.trimmingCharacters(in: .newlines)
        if !p.hasPrefix("/") { p = "/" + p }
        while p.contains("//") {
            p = p.replacingOccurrences(of: "//", with: "/")
        }
        while p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        return p
    }

    public static func parentRemotePath(of path: String) -> String {
        let normalized = normalizeRemotePath(path)
        let utf8 = normalized.utf8
        if utf8.count <= 1 { return "/" }
        if let idx = utf8.lastIndex(of: 0x2F) {
            if idx == utf8.startIndex { return "/" }
            return String(normalized[..<idx])
        }
        return "/"
    }

    /// Validates a single remote filename/folder component for local filesystem creation.
    /// Rejects empty names, `.`, `..`, leading/trailing path separators, and path traversal sequences.
    public static func safeLocalComponent(_ rawName: String) -> String? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return nil }
        if trimmed.contains("\0") { return nil }
        if trimmed.hasPrefix("/") || trimmed.contains("/") || trimmed.contains("\\") {
            return nil
        }
        return trimmed.precomposedStringWithCanonicalMapping
    }

    /// Resolves a remote entry name strictly inside `baseDir`, blocking path traversal (e.g. `../foo`, `/etc/passwd`, `..`).
    public static func safeLocalDestination(baseDir: URL, relativeName: String, isDirectory: Bool = false) -> URL? {
        guard let safeName = safeLocalComponent(relativeName) else { return nil }
        let baseStd = baseDir.standardizedFileURL
        let basePath = baseStd.path.hasSuffix("/") ? baseStd.path : baseStd.path + "/"
        let candidate = baseStd.appendingPathComponent(safeName, isDirectory: isDirectory).standardizedFileURL
        guard candidate.path.hasPrefix(basePath), candidate.path != baseStd.path else {
            return nil
        }
        return candidate
    }

    /// Computes naive date for the first non-directory entry from raw listing (used for MDTM timezone calibration).
    public static func firstFileNaiveDate(rawData: Data, format: ListingFormat, referenceDate: Date = Date()) -> (rawNameBytes: Data, naiveDate: Date)? {
        guard format == .unix || format == .windowsDOS || format == .huaweiVRP else { return nil }
        for line in splitRawLines(rawData) where !line.isEmpty {
            let entry: RawParsedEntry?
            switch format {
            case .windowsDOS: entry = parseWindowsDOSLine(line)
            case .huaweiVRP: entry = parseHuaweiVRPLine(line, referenceDate: referenceDate)
            case .unix: entry = parseUnixLine(line, referenceDate: referenceDate)
            default: entry = nil
            }
            if let e = entry, !e.isDirectory, !shouldIgnoreEntryName(e.rawNameBytes), let naive = e.naiveModifiedAt {
                return (e.rawNameBytes, naive)
            }
        }
        return nil
    }

    // MARK: - Raw Byte Splitting

    private static func splitRawLines(_ data: Data) -> [Data] {
        var lines: [Data] = []
        var start = data.startIndex
        let end = data.endIndex
        var idx = start
        while idx < end {
            if data[idx] == 0x0A { // '\n'
                var lineEnd = idx
                if lineEnd > start && data[data.index(before: lineEnd)] == 0x0D { // '\r'
                    lineEnd = data.index(before: lineEnd)
                }
                lines.append(data[start..<lineEnd])
                start = data.index(after: idx)
            }
            idx = data.index(after: idx)
        }
        if start < end {
            var lineEnd = end
            if lineEnd > start && data[data.index(before: lineEnd)] == 0x0D {
                lineEnd = data.index(before: lineEnd)
            }
            if lineEnd > start {
                lines.append(data[start..<lineEnd])
            }
        }
        return lines
    }

    private static func shouldIgnoreEntryName(_ raw: Data) -> Bool {
        if raw.isEmpty { return true }
        if raw == Data([0x2E]) || raw == Data([0x2E, 0x2E]) { return true } // "." or ".."
        return false
    }

    /// Splits a raw line into whitespace-delimited ASCII byte ranges (keeping non-ASCII bytes intact).
    private static func tokenizeByteRanges(_ line: Data) -> [Range<Data.Index>] {
        var ranges: [Range<Data.Index>] = []
        var idx = line.startIndex
        let end = line.endIndex
        while idx < end {
            while idx < end && (line[idx] == 0x20 || line[idx] == 0x09) {
                idx = line.index(after: idx)
            }
            guard idx < end else { break }
            let tokenStart = idx
            while idx < end && line[idx] != 0x20 && line[idx] != 0x09 {
                idx = line.index(after: idx)
            }
            ranges.append(tokenStart..<idx)
        }
        return ranges
    }

    private static func asciiString(_ line: Data, _ range: Range<Data.Index>) -> String {
        String(bytes: line[range], encoding: .ascii) ?? ""
    }

    // MARK: - 1. RFC 3659 MLSD

    private static func parseMLSDLine(_ line: Data) -> RawParsedEntry? {
        // Format: fact=val;fact=val; <filename>
        // Find "; " delimiter separating ASCII facts from raw filename bytes.
        var splitIndex: Data.Index?
        var i = line.startIndex
        let end = line.endIndex
        while i < end {
            let next = line.index(after: i)
            if line[i] == 0x3B && next < end && line[next] == 0x20 { // "; "
                splitIndex = i
                break
            }
            i = next
        }
        guard let sep = splitIndex else { return nil }
        let factsData = line[line.startIndex..<sep]
        let nameStart = line.index(sep, offsetBy: 2)
        guard nameStart <= end else { return nil }
        let rawNameBytes = Data(line[nameStart..<end])

        guard let factsStr = String(data: factsData, encoding: .ascii) else { return nil }
        var isDir = false
        var isSymlink = false
        var rawType = ""
        var size: Int64 = 0
        var modUTC: Date?
        var mlsdPerm: String?
        var unixMode: String?

        var hasType = false
        for part in factsStr.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = kv[0].lowercased()
            let val = String(kv[1])
            switch key {
            case "type":
                hasType = true
                let t = val.lowercased()
                if t == "cdir" || t == "pdir" {
                    return nil
                }
                rawType = t
            case "size", "sizd":
                size = Int64(val) ?? size
            case "modify":
                modUTC = TimeCalibrator.parseUTCCompactTimestamp(val)
            case "unix.mode":
                unixMode = val
            case "perm":
                mlsdPerm = val
            default:
                break
            }
        }
        guard hasType else { return nil }
        if rawType == "dir" {
            isDir = true
        } else if rawType.contains("slink") || rawType.contains("symlink") {
            isSymlink = true
            if let p = mlsdPerm?.lowercased(), (p.contains("e") || p.contains("l")) {
                isDir = true
            }
        }
        let perms = unixMode ?? mlsdPerm

        return RawParsedEntry(
            rawNameBytes: rawNameBytes,
            isDirectory: isDir,
            isSymlink: isSymlink,
            symlinkTargetBytes: nil,
            size: size,
            utcModifiedAt: modUTC,
            naiveModifiedAt: nil,
            permissions: perms,
            owner: nil
        )
    }

    // MARK: - 2. Windows IIS / MS-DOS

    private static func parseWindowsDOSLine(_ line: Data) -> RawParsedEntry? {
        // Format: MM-DD-YY  hh:mma       <DIR>          Folder Name
        // Format: 12-28-26  03:45PM                12345 文件名.pptx
        let tokens = tokenizeByteRanges(line)
        guard tokens.count >= 4 else { return nil }

        let dateTok = asciiString(line, tokens[0])
        let timeTok = asciiString(line, tokens[1])
        let sizeOrDirTok = asciiString(line, tokens[2])

        guard (dateTok.contains("-") || dateTok.contains("/")),
              timeTok.contains(":"),
              let naiveDate = TimeCalibrator.parseWindowsDate(dateToken: dateTok, timeToken: timeTok) else {
            return nil
        }

        let isDir: Bool
        let size: Int64
        if sizeOrDirTok.uppercased() == "<DIR>" {
            isDir = true
            size = 0
        } else if let s = Int64(sizeOrDirTok) {
            isDir = false
            size = s
        } else {
            return nil
        }

        let rawNameBytes = Data(line[tokens[3].lowerBound..<line.endIndex])
        return RawParsedEntry(
            rawNameBytes: rawNameBytes,
            isDirectory: isDir,
            isSymlink: false,
            symlinkTargetBytes: nil,
            size: size,
            utcModifiedAt: nil,
            naiveModifiedAt: naiveDate,
            permissions: isDir ? "drwxr-xr-x" : "-rw-r--r--",
            owner: nil
        )
    }

    // MARK: - 3. Huawei VRP / Embedded Network Device Listing

    private static func parseHuaweiVRPLine(_ line: Data, referenceDate: Date) -> RawParsedEntry? {
        // Example: `    0  drw-         -  Dec 28 2026 15:30:00   logfile`
        // Example: `    1  -rw-     12345  Dec 28 2026 15:30:00   vrpcfg.zip`
        let tokens = tokenizeByteRanges(line)
        guard tokens.count >= 8 else { return nil }
        let idxTok = asciiString(line, tokens[0])
        let permTok = asciiString(line, tokens[1])
        guard Int(idxTok) != nil,
              permTok.count >= 4 && (permTok.hasPrefix("d") || permTok.hasPrefix("-")) else {
            return nil
        }

        let sizeTok = asciiString(line, tokens[2])
        let monthTok = asciiString(line, tokens[3])
        let dayTok = asciiString(line, tokens[4])
        let yearTok = asciiString(line, tokens[5])
        let timeTok = asciiString(line, tokens[6])

        guard let naive = TimeCalibrator.parseUnixDate(
            monthToken: monthTok,
            dayToken: dayTok,
            thirdToken: yearTok,
            fourthTimeToken: timeTok,
            referenceDate: referenceDate
        ) else {
            return nil
        }

        let isDir = permTok.hasPrefix("d")
        let size = Int64(sizeTok) ?? 0
        let rawNameBytes = Data(line[tokens[7].lowerBound..<line.endIndex])
        return RawParsedEntry(
            rawNameBytes: rawNameBytes,
            isDirectory: isDir,
            isSymlink: false,
            symlinkTargetBytes: nil,
            size: size,
            utcModifiedAt: nil,
            naiveModifiedAt: naive,
            permissions: permTok,
            owner: nil
        )
    }

    // MARK: - 4. Unix / Linux `ls -l`

    private static func parseUnixLine(_ line: Data, referenceDate: Date) -> RawParsedEntry? {
        // Skip "total 123" header
        if line.starts(with: Data("total ".utf8)) { return nil }

        let tokens = tokenizeByteRanges(line)
        guard tokens.count >= 8 else { return nil }

        let permTok = asciiString(line, tokens[0])
        guard permTok.count >= 10,
              let first = permTok.first,
              ["-", "d", "l", "b", "c", "p", "s"].contains(first) else {
            return nil
        }

        let isDir = (first == "d")
        let isSymlink = (first == "l")
        let ownerTok = asciiString(line, tokens[2])

        func decodeToken(_ idx: Int) -> String {
            let d = Data(line[tokens[idx]])
            return String(data: d, encoding: .utf8)
                ?? String(data: d, encoding: RemoteEncodingOption.gb18030.stringEncoding)
                ?? asciiString(line, tokens[idx])
        }

        var matchedDate: Date?
        var dateAnchorIdx = -1
        var dateEndIdx = -1
        let maxAnchor = min(tokens.count - 3, 8)
        if maxAnchor >= 3 {
            for dIdx in 3...maxAnchor {
                if dIdx + 3 < tokens.count {
                    if let dt = TimeCalibrator.parseUnixDate(
                        monthToken: decodeToken(dIdx),
                        dayToken: decodeToken(dIdx + 1),
                        thirdToken: asciiString(line, tokens[dIdx + 2]),
                        referenceDate: referenceDate
                    ) {
                        matchedDate = dt
                        dateAnchorIdx = dIdx
                        dateEndIdx = dIdx + 2
                        break
                    }
                }
                if dIdx + 2 < tokens.count {
                    let t0 = asciiString(line, tokens[dIdx])
                    let t1 = asciiString(line, tokens[dIdx + 1])
                    if t0.count == 10 && t0.contains("-") && t1.contains(":") {
                        if let dt = TimeCalibrator.parseWindowsDate(dateToken: t0, timeToken: t1) {
                            matchedDate = dt
                            dateAnchorIdx = dIdx
                            dateEndIdx = dIdx + 1
                            break
                        }
                    }
                }
            }
        }
        guard let naiveDate = matchedDate, dateAnchorIdx >= 3, dateEndIdx >= dateAnchorIdx else {
            return nil
        }

        let sizeTok = asciiString(line, tokens[dateAnchorIdx - 1])
        let size: Int64 = (first == "b" || first == "c") ? 0 : (Int64(sizeTok) ?? 0)

        let afterTimeIdx = line.index(after: tokens[dateEndIdx].upperBound)
        let nameStart = afterTimeIdx <= line.endIndex ? afterTimeIdx : tokens[dateEndIdx + 1].lowerBound
        var rawName = Data(line[nameStart..<line.endIndex])
        var symlinkTarget: Data?
        if isSymlink {
            let arrow = Data(" -> ".utf8)
            if let range = rawName.range(of: arrow) {
                symlinkTarget = Data(rawName[range.upperBound..<rawName.endIndex])
                rawName = Data(rawName[rawName.startIndex..<range.lowerBound])
            }
        }

        return RawParsedEntry(
            rawNameBytes: rawName,
            isDirectory: isDir,
            isSymlink: isSymlink,
            symlinkTargetBytes: symlinkTarget,
            size: size,
            utcModifiedAt: nil,
            naiveModifiedAt: naiveDate,
            permissions: permTok,
            owner: ownerTok
        )
    }

    // MARK: - 5. EPLF

    private static func parseEPLFLine(_ line: Data) -> RawParsedEntry? {
        // Example: +i8388621.48594,m825718503,r,s280,\tfile.txt
        guard line.first == 0x2B else { return nil } // '+'
        guard let tabIndex = line.firstIndex(of: 0x09) else { return nil } // '\t'
        let factsBytes = line[line.index(after: line.startIndex)..<tabIndex]
        let rawName = Data(line[line.index(after: tabIndex)..<line.endIndex])
        guard let facts = String(data: factsBytes, encoding: .ascii) else { return nil }

        var isDir = false
        var size: Int64 = 0
        var modUTC: Date?
        for fact in facts.split(separator: ",") {
            guard let ch = fact.first else { continue }
            let val = fact.dropFirst()
            switch ch {
            case "/": isDir = true
            case "s": size = Int64(val) ?? 0
            case "m":
                if let ts = TimeInterval(val) {
                    modUTC = Date(timeIntervalSince1970: ts)
                }
            default: break
            }
        }
        return RawParsedEntry(
            rawNameBytes: rawName,
            isDirectory: isDir,
            isSymlink: false,
            symlinkTargetBytes: nil,
            size: size,
            utcModifiedAt: modUTC,
            naiveModifiedAt: nil,
            permissions: nil,
            owner: nil
        )
    }
}
