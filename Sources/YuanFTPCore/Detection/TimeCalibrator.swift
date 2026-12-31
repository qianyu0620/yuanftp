import Foundation

public enum TimeCalibrator {
    private static let utcTZ = TimeZone(secondsFromGMT: 0)!

    /// Parses RFC 3659 MLSD/MDTM UTC timestamp (`YYYYMMDDHHMMSS` or `YYYYMMDDHHMMSS.sss`).
    public static func parseUTCCompactTimestamp(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 14 else { return nil }
        let prefix = String(trimmed.prefix(14))
        guard let year = Int(prefix.prefix(4)),
              let month = Int(prefix.dropFirst(4).prefix(2)),
              let day = Int(prefix.dropFirst(6).prefix(2)),
              let hour = Int(prefix.dropFirst(8).prefix(2)),
              let minute = Int(prefix.dropFirst(10).prefix(2)),
              let second = Int(prefix.dropFirst(12).prefix(2)) else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = utcTZ
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return comps.date
    }

    /// Parses Windows IIS/DOS timestamp like `12-28-26  03:45PM` or `2026-12-28  15:45`.
    /// Returns a naive wall-clock Date interpreted in UTC before server timezone offset calibration.
    public static func parseWindowsDate(dateToken: String, timeToken: String) -> Date? {
        let dateParts = dateToken.split(whereSeparator: { $0 == "-" || $0 == "/" })
        guard dateParts.count == 3 else { return nil }
        guard let p0 = Int(dateParts[0]), let p1 = Int(dateParts[1]), let p2 = Int(dateParts[2]) else { return nil }

        let year: Int
        let month: Int
        let day: Int
        if dateParts[0].count == 4 {
            // YYYY-MM-DD
            year = p0; month = p1; day = p2
        } else {
            // MM-DD-YY or MM-DD-YYYY (standard IIS)
            month = p0; day = p1
            year = p2 < 100 ? (p2 < 70 ? 2000 + p2 : 1900 + p2) : p2
        }

        let upper = timeToken.uppercased()
        let isPM = upper.hasSuffix("PM")
        let isAM = upper.hasSuffix("AM")
        let cleanedTime = upper
            .replacingOccurrences(of: "AM", with: "")
            .replacingOccurrences(of: "PM", with: "")
        let timeParts = cleanedTime.split(separator: ":")
        guard timeParts.count >= 2,
              var hour = Int(timeParts[0]),
              let minute = Int(timeParts[1]) else {
            return nil
        }
        let second = timeParts.count >= 3 ? (Int(timeParts[2]) ?? 0) : 0

        if isPM && hour < 12 { hour += 12 }
        if isAM && hour == 12 { hour = 0 }

        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = utcTZ
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return comps.date
    }

    private static let monthMap: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
        "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12,
        "1月": 1, "2月": 2, "3月": 3, "4月": 4, "5月": 5, "6月": 6,
        "7月": 7, "8月": 8, "9月": 9, "10月": 10, "11月": 11, "12月": 12
    ]

    /// Parses Unix `ls -l` date (`MMM dd HH:mm` or `MMM dd yyyy`) or VRP (`MMM dd yyyy HH:mm:ss`)
    /// as naive wall-clock UTC date, fixing missing-year rollover so dates are not placed in the future.
    public static func parseUnixDate(monthToken: String, dayToken: String, thirdToken: String, fourthTimeToken: String? = nil, referenceDate: Date = Date()) -> Date? {
        let lowerMonth = monthToken.lowercased()
        let month: Int
        if let mapped = monthMap[lowerMonth] {
            month = mapped
        } else if lowerMonth.hasSuffix("月"), let m = Int(lowerMonth.dropLast()) {
            month = m
        } else {
            return nil
        }

        let cleanDay = dayToken.replacingOccurrences(of: "日", with: "")
        guard let day = Int(cleanDay), (1...31).contains(day) else { return nil }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utcTZ

        var year: Int
        var hour = 0
        var minute = 0
        var second = 0

        if let fourth = fourthTimeToken, let y = Int(thirdToken), (1970...2100).contains(y) {
            // Huawei VRP: MMM dd yyyy HH:mm:ss
            year = y
            let parts = fourth.split(separator: ":")
            if parts.count >= 2 {
                hour = Int(parts[0]) ?? 0
                minute = Int(parts[1]) ?? 0
                second = parts.count >= 3 ? (Int(parts[2]) ?? 0) : 0
            }
        } else if thirdToken.contains(":") {
            // Unix missing year: HH:mm
            let parts = thirdToken.split(separator: ":")
            hour = Int(parts[0]) ?? 0
            minute = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
            second = parts.count >= 3 ? (Int(parts[2]) ?? 0) : 0
            year = cal.component(.year, from: referenceDate)

            var testComps = DateComponents()
            testComps.calendar = cal
            testComps.timeZone = utcTZ
            testComps.year = year
            testComps.month = month
            testComps.day = day
            testComps.hour = hour
            testComps.minute = minute
            testComps.second = second
            // Handle Feb 29 in non-leap reference years by stepping back to the previous valid leap year.
            var backsteps = 0
            while !testComps.isValidDate(in: cal) && backsteps < 4 {
                year -= 1
                testComps.year = year
                backsteps += 1
            }
            if let candidate = testComps.date {
                let diff = candidate.timeIntervalSince(referenceDate)
                if diff > 36 * 3600 {
                    // Roll back one year (standard Unix ls -l rollover behavior).
                    year -= 1
                    testComps.year = year
                    backsteps = 0
                    while !testComps.isValidDate(in: cal) && backsteps < 4 {
                        year -= 1
                        testComps.year = year
                        backsteps += 1
                    }
                } else if diff < -185 * 86400 {
                    // Forward New Year rollover for UTC+N servers (e.g. Jan 1 02:00 CST while UTC is Dec 31 18:00).
                    var nextComps = testComps
                    nextComps.year = year + 1
                    if nextComps.isValidDate(in: cal),
                       let nextCandidate = nextComps.date,
                       nextCandidate.timeIntervalSince(referenceDate) <= 36 * 3600 {
                        year += 1
                    }
                }
            }
        } else if let y = Int(thirdToken), (1970...2100).contains(y) {
            year = y
        } else {
            return nil
        }

        var comps = DateComponents()
        comps.calendar = cal
        comps.timeZone = utcTZ
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return comps.date
    }

    /// Computes server timezone offset in seconds by comparing a naive LIST timestamp against MDTM UTC timestamp.
    /// Rounds to nearest 15 minutes (900 seconds). Returns offset such that `trueUTC = naiveDate - offset`.
    public static func computeTimezoneOffset(naiveListDate: Date, mdtmUTCDate: Date) -> Int? {
        let diff = naiveListDate.timeIntervalSince(mdtmUTCDate)
        // Reasonable timezone range: -14h to +14h
        guard abs(diff) <= 14.5 * 3600 else { return nil }
        let rounded = Int((diff / 900.0).rounded()) * 900
        return rounded
    }

    /// Applies detected server timezone offset to a naive LIST date so it becomes true UTC (automatically displayed in Mac local TZ).
    public static func applyServerOffset(_ naiveDate: Date?, offsetSeconds: Int) -> Date? {
        guard let naiveDate else { return nil }
        return naiveDate.addingTimeInterval(TimeInterval(-offsetSeconds))
    }

    /// Syncs remote modification timestamp onto a downloaded local file.
    public static func applyModificationDate(_ date: Date?, toLocalURL url: URL) {
        guard let date else { return }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private static let formatterLock = NSLock()
    private static var cachedLocalFormatters: [String: DateFormatter] = [:]

    /// Formats a date in the user's local Mac timezone for display (cached DateFormatter per locale/timezone).
    public static func formatLocal(_ date: Date?) -> String {
        guard let date else { return "--" }
        let locale = AppSettings.shared.resolvedLocale
        let tz = TimeZone.current
        let key = "\(locale.identifier)|\(tz.identifier)"
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let formatter: DateFormatter
        if let existing = cachedLocalFormatters[key] {
            formatter = existing
        } else {
            let created = DateFormatter()
            created.locale = locale
            created.timeZone = tz
            created.dateFormat = "yyyy-MM-dd HH:mm"
            cachedLocalFormatters[key] = created
            formatter = created
        }
        return formatter.string(from: date)
    }
}
