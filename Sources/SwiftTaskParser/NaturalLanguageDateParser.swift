import Foundation

// MARK: - Output Types

/// The type of token matched in the input text.
public enum TokenType: Sendable {
    case date
    case time
    case duration
    case timeRange
    case priority
    case recurrence
}

/// Result of parsing natural language task input.
public struct ParsedTaskInput: Sendable {
    /// The input text with all recognized tokens stripped and whitespace normalized.
    public let cleanedTitle: String
    /// Resolved date (today, tomorrow, next monday, etc.).
    public let date: Date?
    /// Parsed start time as (hour: 0-23, minute: 0-59).
    public let time: (hour: Int, minute: Int)?
    /// Parsed end time for ranges like "3-4pm", "from 2 to 3:30pm".
    public let endTime: (hour: Int, minute: Int)?
    /// Parsed duration in minutes. Auto-computed from time range if not explicitly given.
    public let durationMinutes: Int?
    /// Parsed priority (!, !!, !!!, p1/p2/p3, high/low priority).
    public let priority: String?
    /// Parsed recurrence hint ("daily", "weekly", "every monday").
    public let recurrence: String?
    /// Ranges of matched tokens in the *original* input string.
    public let highlights: [(range: Range<String.Index>, type: TokenType)]
}

// MARK: - Parser

/// Extracts scheduling information from a short task description.
///
/// Choose the language of the input so, for example, French "mon" stays in
/// the title while English "mon" can stand for Monday. English, French,
/// Spanish, Portuguese, German and Dutch have language-specific rules.
/// Other languages use only shared numeric date, time and priority rules.
public struct NaturalLanguageDateParser {

    private let calendar = Calendar.current
    private let language: Language
    private let locale: Locale

    /// - Parameters:
    ///   - languageCode: the language of the input text ("en", "fr", "pt-BR", …).
    ///   - locale: decides the day/month order of slash dates ("3/15" vs "15/3").
    public init(languageCode: String, locale: Locale = .current) {
        self.language = Language(code: languageCode)
        self.locale = locale
    }

    /// Parse the given text, resolving relative dates against `baseDate` (defaults to now).
    public func parse(_ text: String, baseDate: Date = Date()) -> ParsedTaskInput {
        guard language == .english else { return parseLocalized(text, baseDate: baseDate) }

        var matches: [(range: Range<String.Index>, type: TokenType, order: Int)] = []
        var index = 0

        // 1) Time ranges first — "from 3 to 4pm", "3-4pm", "3p-4:30p", "between 2 and 4pm"
        for m in timeRangeMatches(in: text) {
            matches.append((m.range, .timeRange, index))
            index += 1
        }

        // 2) Combined durations — "1h30m", "1h 30m", "1 hour 30 minutes"
        for m in combinedDurationMatches(in: text) {
            if !overlaps(m.range, with: matches) {
                matches.append((m.range, .duration, index))
                index += 1
            }
        }

        // 3) Simple durations — "30m", "1.5h", "for 45 minutes", "half an hour", "quarter hour"
        for m in durationMatches(in: text) {
            if !overlaps(m.range, with: matches) {
                matches.append((m.range, .duration, index))
                index += 1
            }
        }

        // 4) Recurrence — "every monday", "weekly", "daily" (before dates to avoid "every monday" partial-matching day)
        for m in recurrenceMatches(in: text) {
            if !overlaps(m.range, with: matches) {
                matches.append((m.range, .recurrence, index))
                index += 1
            }
        }

        // 5) Dates — "tomorrow", "next friday", "in 3 days", "march 15th", "3/15", "day after tomorrow", etc.
        for m in dateMatches(in: text, baseDate: baseDate) {
            if !overlaps(m.range, with: matches) {
                matches.append((m.range, .date, index))
                index += 1
            }
        }

        // 6) Times — "@2pm", "at 3:30p", "3p", "noon", "morning", etc.
        for m in timeMatches(in: text) {
            if !overlaps(m.range, with: matches) {
                matches.append((m.range, .time, index))
                index += 1
            }
        }

        // 7) Priority — "!!!", "p1", "high priority", "!important"
        for m in priorityMatches(in: text) {
            if !overlaps(m.range, with: matches) {
                matches.append((m.range, .priority, index))
                index += 1
            }
        }

        // Sort by position for highlight output
        matches.sort { $0.range.lowerBound < $1.range.lowerBound }

        // Resolve values
        let resolvedDate = resolveDate(from: text, matches: matches, baseDate: baseDate)
        let resolvedTimeRange = resolveTimeRange(from: text, matches: matches)
        let resolvedTime = resolvedTimeRange?.start ?? resolveTime(from: text, matches: matches)
        let resolvedEndTime = resolvedTimeRange?.end
        let explicitDuration = resolveDuration(from: text, matches: matches)
        let rangeDuration = computeRangeDuration(start: resolvedTime, end: resolvedEndTime)
        let resolvedDuration = explicitDuration ?? rangeDuration
        let resolvedPriority = resolvePriority(from: text, matches: matches)
        let resolvedRecurrence = resolveRecurrence(from: text, matches: matches)

        let cleaned = buildCleanedTitle(from: text, matches: matches)
        let highlights = matches.map { (range: $0.range, type: $0.type) }

        return ParsedTaskInput(
            cleanedTitle: cleaned,
            date: resolvedDate,
            time: resolvedTime,
            endTime: resolvedEndTime,
            durationMinutes: resolvedDuration,
            priority: resolvedPriority,
            recurrence: resolvedRecurrence,
            highlights: highlights
        )
    }

    // MARK: - Token Match

    private struct TokenMatch {
        let range: Range<String.Index>
        let value: String
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ TIME RANGE MATCHING
    // └──────────────────────────────────────────────────────────────────────────

    private func timeRangeMatches(in text: String) -> [TokenMatch] {
        // Time atom: "3", "3:30", "3p", "3pm", "3:30pm", "3:30p", "15:00"
        let timeAtom = #"\d{1,2}(?::\d{2})?\s*(?:am|pm|a|p)?"#
        let patterns: [String] = [
            // "from 3 to 4pm", "from 3:30pm to 5p", "from 3p to 4:30pm"
            #"(?:from\s+)"# + "(" + timeAtom + ")" + #"\s+(?:to|until|til|till|-)\s+"# + "(" + timeAtom + ")",
            // "between 2 and 4pm", "between 2pm and 4:30pm"
            #"(?:between\s+)"# + "(" + timeAtom + ")" + #"\s+(?:and|&)\s+"# + "(" + timeAtom + ")",
            // "3-4pm", "3pm-4pm", "3:30-4:30pm", "3p-4p", "15:00-16:00"
            "(" + timeAtom + ")" + #"\s*[-–]\s*"# + "(" + timeAtom + ")",
        ]
        var results: [TokenMatch] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            let nsRange = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: nsRange) {
                guard let range = Range(match.range, in: text) else { continue }
                let value = String(text[range])
                // Validate that at least the end token has am/pm/a/p or uses 24h format,
                // to avoid matching things like "chapter 3-4" as a time range
                if let endRange = Range(match.range(at: 2), in: text) {
                    let endToken = String(text[endRange]).lowercased()
                    let hasTimeSuffix = endToken.contains(where: { "apm".contains($0) && $0.isLetter })
                        || endToken.contains(":")
                        || (Int(endToken.filter(\.isNumber)) ?? 0) >= 13
                    if !hasTimeSuffix { continue }
                }
                if !results.contains(where: { overlapsRanges($0.range, range) }) {
                    results.append(TokenMatch(range: range, value: value))
                }
            }
        }
        return results
    }

    /// Parse a time range string into start and end times.
    private func parseTimeRange(from token: String) -> (start: (hour: Int, minute: Int), end: (hour: Int, minute: Int))? {
        // Extract two time atoms from the token
        let timeAtomPattern = #"(\d{1,2}(?::\d{2})?)\s*(am|pm|a|p)?"#
        guard let regex = try? NSRegularExpression(pattern: timeAtomPattern, options: .caseInsensitive) else { return nil }
        let nsRange = NSRange(token.startIndex..., in: token)
        let atomMatches = regex.matches(in: token, range: nsRange)
        guard atomMatches.count >= 2 else { return nil }

        func extractAtom(_ match: NSTextCheckingResult) -> (digits: String, suffix: String?)? {
            guard let digitsRange = Range(match.range(at: 1), in: token) else { return nil }
            let suffix: String? = match.range(at: 2).location != NSNotFound
                ? Range(match.range(at: 2), in: token).map { String(token[$0]).lowercased() }
                : nil
            return (String(token[digitsRange]), suffix)
        }

        guard let startAtom = extractAtom(atomMatches[0]),
              let endAtom = extractAtom(atomMatches[1]) else { return nil }

        // If start has no suffix but end does, inherit end's suffix for the start
        let endSuffix = normalizeSuffix(endAtom.suffix)
        let startSuffix = normalizeSuffix(startAtom.suffix) ?? endSuffix

        guard let startTime = parseTimeDigits(startAtom.digits, suffix: startSuffix),
              let endTime = parseTimeDigits(endAtom.digits, suffix: endSuffix) else { return nil }

        return (startTime, endTime)
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ DURATION MATCHING
    // └──────────────────────────────────────────────────────────────────────────

    /// Combined durations: "1h30m", "1h 30m", "1 hour 30 minutes", "2hrs 15min"
    private func combinedDurationMatches(in text: String) -> [TokenMatch] {
        let patterns: [String] = [
            // "1h30m", "1h 30m", "2h30min", "1hr 30min"
            #"(?:for\s+)?\d+(?:\.\d+)?\s*(?:hours?|hrs?|h)\s*\d+\s*(?:minutes?|mins?|m)\b"#,
        ]
        return matchPatterns(patterns, in: text)
    }

    /// Simple single-unit durations.
    private func durationMatches(in text: String) -> [TokenMatch] {
        let patterns: [String] = [
            // "for 1.5h", "for 2 hours", "for 45m", "for 30 minutes", "for 15 min", "for 1hr"
            #"(?:for\s+)\d+(?:\.\d+)?\s*(?:hours?|hrs?|h)\b"#,
            #"(?:for\s+)\d+\s*(?:minutes?|mins?|m)\b"#,
            // Without "for": "1.5h", "45m", etc. (word boundary ensures no collision)
            #"\b\d+(?:\.\d+)?\s*(?:hours?|hrs?|h)\b"#,
            #"\b\d+\s*(?:minutes?|mins?|m)\b"#,
            #"\bhalf\s+(?:an?\s+)?hour\b"#,
            #"\bquarter\s+(?:of\s+an?\s+|an?\s+)?hour\b"#,
        ]
        return matchPatterns(patterns, in: text)
    }

    private func parseDurationMinutes(from token: String) -> Int? {
        let lower = token.lowercased().trimmingCharacters(in: .whitespaces)

        if lower.contains("half") && lower.contains("hour") { return 30 }
        if lower.contains("quarter") && lower.contains("hour") { return 15 }

        // Strip leading "for "
        let cleaned = lower.hasPrefix("for") ? String(lower.drop(while: { !$0.isNumber })) : lower

        var totalMinutes = 0

        // Hours component: 1.5h, 2 hours, 1hr
        if let hourMatch = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)\s*(?:hours?|hrs?|h)"#, options: .caseInsensitive),
           let result = hourMatch.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
           let numRange = Range(result.range(at: 1), in: cleaned),
           let value = Double(cleaned[numRange]) {
            guard let minutes = Int(exactly: (value * 60).rounded(.towardZero)) else { return nil }
            totalMinutes = minutes
        }

        // Minutes component: 45m, 30 minutes, 15 min
        if let minMatch = try? NSRegularExpression(pattern: #"(\d+)\s*(?:minutes?|mins?|m)\b"#, options: .caseInsensitive),
           let result = minMatch.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
           let numRange = Range(result.range(at: 1), in: cleaned) {
            guard let value = Int(cleaned[numRange]), value <= Int.max - totalMinutes else { return nil }
            totalMinutes += value
        }

        return totalMinutes > 0 ? totalMinutes : nil
    }

    /// Compute duration from a time range.
    private func computeRangeDuration(start: (hour: Int, minute: Int)?, end: (hour: Int, minute: Int)?) -> Int? {
        guard let s = start, let e = end else { return nil }
        var mins = (e.hour * 60 + e.minute) - (s.hour * 60 + s.minute)
        if mins <= 0 { mins += 24 * 60 } // e.g., 11pm to 1am = next day
        return mins > 0 && mins <= 12 * 60 ? mins : nil // cap at 12h for sanity
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ DATE MATCHING
    // └──────────────────────────────────────────────────────────────────────────

    private static let dayNames = #"(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|mon|tues?|wed|thur?s?|fri|sat|sun)"#

    private func dateMatches(in text: String, baseDate: Date) -> [TokenMatch] {
        let dayPattern = Self.dayNames
        let monthPattern = #"(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)"#
        let patterns: [String] = [
            // "day after tomorrow"
            #"\bday\s+after\s+tomorrow\b"#,
            // "in N days/weeks" — "in 3 days", "in a week", "in 2 weeks"
            #"\bin\s+(?:a|an|\d+)\s+(?:days?|weeks?)\b"#,
            // "next/this week", "this weekend", "next weekend"
            #"\b(?:next|this)\s+week(?:end)?\b"#,
            // "next monday", "this friday"
            "\\b(?:next|this)\\s+" + dayPattern + "\\b",
            // Standalone weekday: "monday", "fri" (not preceded by "next"/"this"/"every")
            "(?<!next\\s)(?<!this\\s)(?<!every\\s)\\b" + dayPattern + "\\b",
            // "tomorrow", "tmrw", "tmr", "2morrow"
            #"\b(?:tomorrow|tmrw|tmr|2morrow)\b"#,
            // "today", "tonight" (date portion)
            #"\b(?:today|tonight|tonite)\b"#,
            // "march 15th", "jan 3rd", "dec 2nd", "may 1st"  (with optional ordinal)
            "\\b" + monthPattern + #"\s+\d{1,2}(?:st|nd|rd|th)?\b"#,
            // "15th march", "3rd jan" (reversed)
            #"\b\d{1,2}(?:st|nd|rd|th)\s+of?\s*"# + monthPattern + "\\b",
            // "3/15", "03/15", "3/15/26", "3/15/2026"
            #"\b\d{1,2}/\d{1,2}(?:/\d{2,4})?\b"#,
            // "2026-03-15" ISO format
            #"\b\d{4}-\d{2}-\d{2}\b"#,
            // "end of week", "eow"
            #"\b(?:end\s+of\s+(?:the\s+)?week|eow)\b"#,
        ]
        // Keep invalid numeric dates in the title.
        return matchPatterns(patterns, in: text).filter { match in
            if match.value.contains("/") { return parseSlashDate(match.value, baseDate: baseDate) != nil }
            if match.value.contains("-") { return parseISODate(match.value, baseDate: baseDate) != nil }
            return true
        }
    }

    private func resolveDate(from text: String, matches: [(range: Range<String.Index>, type: TokenType, order: Int)], baseDate: Date) -> Date? {
        guard let dateMatch = matches.first(where: { $0.type == .date }) else { return nil }
        let token = String(text[dateMatch.range]).lowercased().trimmingCharacters(in: .whitespaces)

        // today / tonight
        if token == "today" || token == "tonight" || token == "tonite" {
            return calendar.startOfDay(for: baseDate)
        }

        // tomorrow variants
        if ["tomorrow", "tmrw", "tmr", "2morrow"].contains(token) {
            return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: baseDate))
        }

        // day after tomorrow
        if token.contains("day after tomorrow") {
            return calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: baseDate))
        }

        // "in N days/weeks", "in a week"
        if token.hasPrefix("in ") {
            return parseRelativeOffset(token, baseDate: baseDate)
        }

        // "next week", "this weekend", "next weekend", "end of week", "eow"
        if token.contains("weekend") || token.contains("week") || token.contains("eow") {
            return parseWeekReference(token, baseDate: baseDate)
        }

        // "next monday", "this friday"
        if token.hasPrefix("next ") || token.hasPrefix("this ") {
            let dayName = String(token.split(separator: " ").last ?? "")
            if let weekday = weekdayNumber(for: dayName) {
                let isNext = token.hasPrefix("next ")
                return nextOccurrence(of: weekday, after: baseDate, skipThisWeek: isNext)
            }
        }

        // Standalone weekday: "monday", "fri" -> next occurrence
        if let weekday = weekdayNumber(for: token) {
            return nextOccurrence(of: weekday, after: baseDate, skipThisWeek: false)
        }

        // ISO: "2026-03-15"
        if token.contains("-") && token.count >= 8 {
            if let isoDate = parseISODate(token, baseDate: baseDate) { return isoDate }
        }

        // "march 15th", "jan 3", "15th of march"
        if let monthDate = parseMonthDay(token, baseDate: baseDate) {
            return monthDate
        }

        // "3/15", "3/15/26"
        if token.contains("/") {
            if let slashDate = parseSlashDate(token, baseDate: baseDate) { return slashDate }
        }

        return nil
    }

    /// "in 3 days", "in a week", "in 2 weeks"
    private func parseRelativeOffset(_ token: String, baseDate: Date) -> Date? {
        let lower = token.lowercased()
        // "in a week" / "in a day"
        if lower.contains("a week") || lower.contains("an week") {
            return calendar.date(byAdding: .day, value: 7, to: calendar.startOfDay(for: baseDate))
        }
        if lower.contains("a day") || lower.contains("an day") {
            return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: baseDate))
        }
        // "in N days/weeks"
        guard let regex = try? NSRegularExpression(pattern: #"in\s+(\d+)\s+(days?|weeks?)"#, options: .caseInsensitive),
              let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
              let numRange = Range(match.range(at: 1), in: lower),
              let unitRange = Range(match.range(at: 2), in: lower),
              let count = Int(lower[numRange]) else { return nil }
        let unit = String(lower[unitRange])
        let (days, overflow) = count.multipliedReportingOverflow(by: unit.hasPrefix("week") ? 7 : 1)
        guard !overflow else { return nil }
        return calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: baseDate))
    }

    /// "next week", "this weekend", "end of week", "eow"
    private func parseWeekReference(_ token: String, baseDate: Date) -> Date? {
        let lower = token.lowercased()
        if lower.contains("eow") || lower.contains("end of") {
            // End of this week = Friday
            return nextOccurrence(of: 6, after: baseDate, skipThisWeek: false) // Friday
        }
        if lower.contains("weekend") {
            // Saturday
            let isNext = lower.hasPrefix("next")
            return nextOccurrence(of: 7, after: baseDate, skipThisWeek: isNext) // Saturday
        }
        if lower.hasPrefix("next week") {
            // Next Monday
            return nextOccurrence(of: 2, after: baseDate, skipThisWeek: true) // Monday
        }
        if lower.hasPrefix("this week") {
            // This Friday
            return nextOccurrence(of: 6, after: baseDate, skipThisWeek: false)
        }
        return nil
    }

    private func weekdayNumber(for name: String) -> Int? {
        let map: [String: Int] = [
            "sunday": 1, "sun": 1,
            "monday": 2, "mon": 2,
            "tuesday": 3, "tue": 3, "tues": 3,
            "wednesday": 4, "wed": 4,
            "thursday": 5, "thu": 5, "thurs": 5, "thur": 5,
            "friday": 6, "fri": 6,
            "saturday": 7, "sat": 7,
        ]
        return map[name.lowercased()]
    }

    private func nextOccurrence(of weekday: Int, after date: Date, skipThisWeek: Bool) -> Date? {
        let current = calendar.component(.weekday, from: date)
        var daysAhead = weekday - current
        if daysAhead <= 0 { daysAhead += 7 }
        if skipThisWeek && daysAhead < 7 { daysAhead += 7 }
        return calendar.date(byAdding: .day, value: daysAhead, to: calendar.startOfDay(for: date))
    }

    private func parseMonthDay(_ token: String, baseDate: Date) -> Date? {
        let months: [String: Int] = [
            "jan": 1, "january": 1, "feb": 2, "february": 2, "mar": 3, "march": 3,
            "apr": 4, "april": 4, "may": 5, "jun": 6, "june": 6,
            "jul": 7, "july": 7, "aug": 8, "august": 8, "sep": 9, "sept": 9, "september": 9,
            "oct": 10, "october": 10, "nov": 11, "november": 11, "dec": 12, "december": 12,
        ]

        // Strip ordinal suffixes for parsing
        let cleaned = token
            .replacingOccurrences(of: #"(\d)(st|nd|rd|th)\b"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: " of ", with: " ")
            .trimmingCharacters(in: .whitespaces)

        let parts = cleaned.split(separator: " ")
        guard parts.count == 2 else { return nil }

        var month: Int?
        var day: Int?

        // "march 15" or "15 march"
        if let m = months[String(parts[0]).lowercased()], let d = Int(parts[1]) {
            month = m; day = d
        } else if let d = Int(parts[0]), let m = months[String(parts[1]).lowercased()] {
            month = m; day = d
        }

        guard let m = month, let d = day, d >= 1, d <= 31 else { return nil }

        var components = calendar.dateComponents([.year], from: baseDate)
        components.month = m
        components.day = d
        guard let resolved = calendar.date(from: components) else { return nil }

        if resolved < calendar.startOfDay(for: baseDate) {
            components.year = (components.year ?? 2026) + 1
            return calendar.date(from: components)
        }
        return resolved
    }

    private func parseSlashDate(_ token: String, baseDate: Date) -> Date? {
        let parts = token.split(separator: "/")
        guard parts.count >= 2,
              let first = Int(parts[0]),
              let second = Int(parts[1]) else { return nil }

        let month = monthComesFirst ? first : second
        let day = monthComesFirst ? second : first

        // If year provided: "3/15/26" or "3/15/2026"
        var year: Int?
        if parts.count == 3, let yearPart = Int(parts[2]) {
            year = yearPart < 100 ? 2000 + yearPart : yearPart
        }
        return resolveMonthDay(month: month, day: day, year: year, baseDate: baseDate)
    }

    /// Whether this locale writes the month before the day in numeric dates
    /// (en-US, ja, ko: "3/15"; en-GB, fr, de, hi: "15/3").
    private var monthComesFirst: Bool {
        let pattern = DateFormatter.dateFormat(fromTemplate: "Md", options: 0, locale: locale) ?? ""
        guard let m = pattern.firstIndex(of: "M"), let d = pattern.firstIndex(of: "d") else { return false }
        return m < d
    }

    /// The next occurrence of month/day (this year, or next year once it has passed)
    /// unless `year` is given; nil for impossible dates like 2/30.
    private func resolveMonthDay(month: Int, day: Int, year: Int?, baseDate: Date) -> Date? {
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        var components = calendar.dateComponents([.year], from: baseDate)
        components.month = month
        components.day = day
        if let year { components.year = year }

        guard let resolved = calendar.date(from: components),
              calendar.component(.day, from: resolved) == day else { return nil }

        if year == nil && resolved < calendar.startOfDay(for: baseDate) {
            components.year = (components.year ?? 2026) + 1
            return calendar.date(from: components)
        }
        return resolved
    }

    private func parseISODate(_ token: String, baseDate: Date) -> Date? {
        let parts = token.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              month >= 1, month <= 12, day >= 1, day <= 31 else { return nil }
        return resolveMonthDay(month: month, day: day, year: year, baseDate: baseDate)
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ TIME MATCHING
    // └──────────────────────────────────────────────────────────────────────────

    private func timeMatches(in text: String) -> [TokenMatch] {
        let patterns: [String] = [
            // @2pm, @14:00, @2:30pm, @3p, @3a
            #"@\d{1,2}(?::\d{2})?\s*(?:am|pm|a|p)?"#,
            // "at 2pm", "at 14:00", "at 2:30pm", "at 3p", "at 2"
            #"\bat\s+\d{1,2}(?::\d{2})?\s*(?:am|pm|a|p)?\b"#,
            // "by 5pm", "by 3p", "due 5pm"
            #"\b(?:by|due|before)\s+\d{1,2}(?::\d{2})?\s*(?:am|pm|a|p)\b"#,
            // Standalone with colon: "14:00", "2:30pm", "2:30p"
            #"\b\d{1,2}:\d{2}\s*(?:am|pm|a|p)?\b"#,
            // Standalone with am/pm/a/p: "2pm", "3am", "3p", "11a"
            #"\b\d{1,2}\s*(?:am|pm|a|p)\b"#,
            // Named times
            #"\bnoon\b"#,
            #"\bmidnight\b"#,
            #"\b(?:early\s+)?morning\b"#,
            #"\bafternoon\b"#,
            #"\bevening\b"#,
            #"\b(?:eod|end\s+of\s+day)\b"#,
        ]
        return matchPatterns(patterns, in: text)
    }

    private func parseTime(from token: String) -> (hour: Int, minute: Int)? {
        let lower = token.lowercased().trimmingCharacters(in: .whitespaces)

        // Named times
        if lower == "noon" { return (12, 0) }
        if lower == "midnight" { return (0, 0) }
        if lower.contains("morning") { return lower.contains("early") ? (7, 0) : (9, 0) }
        if lower == "afternoon" { return (14, 0) }
        if lower == "evening" { return (18, 0) }
        if lower == "eod" || lower.contains("end of day") { return (17, 0) }

        // Strip leading prefixes
        var cleaned = lower
        for prefix in ["at ", "by ", "due ", "before ", "@"] {
            if cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        // Detect am/pm/a/p suffix
        let suffix = extractTimeSuffix(from: cleaned)
        cleaned = cleaned
            .replacingOccurrences(of: #"\s*(am|pm|a|p)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)

        return parseTimeDigits(cleaned, suffix: suffix)
    }

    /// Parse "3", "14", "3:30" into (hour, minute) applying the am/pm suffix.
    private func parseTimeDigits(_ digits: String, suffix: String?) -> (hour: Int, minute: Int)? {
        var hour: Int
        var minute: Int = 0

        if digits.contains(":") {
            let parts = digits.split(separator: ":")
            guard parts.count == 2,
                  let h = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                  let m = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
            hour = h
            minute = m
        } else {
            guard let h = Int(digits.trimmingCharacters(in: .whitespaces)) else { return nil }
            hour = h
        }

        // Apply AM/PM
        switch suffix {
        case "pm", "p":
            if hour < 12 { hour += 12 }
        case "am", "a":
            if hour == 12 { hour = 0 }
        default:
            // No suffix — for bare numbers like "at 3", infer PM for hours 1-6 (school hours)
            if hour >= 1 && hour <= 6 { hour += 12 }
        }

        guard hour >= 0, hour <= 23, minute >= 0, minute <= 59 else { return nil }
        return (hour, minute)
    }

    /// Normalize "a" -> "am", "p" -> "pm", or nil
    private func normalizeSuffix(_ raw: String?) -> String? {
        guard let s = raw?.lowercased().trimmingCharacters(in: .whitespaces) else { return nil }
        switch s {
        case "a", "am": return "am"
        case "p", "pm": return "pm"
        default: return nil
        }
    }

    /// Extract trailing am/pm/a/p from a time string.
    private func extractTimeSuffix(from text: String) -> String? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
        if lower.hasSuffix("pm") { return "pm" }
        if lower.hasSuffix("am") { return "am" }
        // Single char: only match if preceded by a digit (to avoid matching random words ending in p/a)
        if lower.hasSuffix("p") && lower.count >= 2 && lower[lower.index(lower.endIndex, offsetBy: -2)].isNumber { return "pm" }
        if lower.hasSuffix("a") && lower.count >= 2 && lower[lower.index(lower.endIndex, offsetBy: -2)].isNumber { return "am" }
        return nil
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ PRIORITY MATCHING
    // └──────────────────────────────────────────────────────────────────────────

    private func priorityMatches(in text: String) -> [TokenMatch] {
        let patterns: [String] = [
            // "!!!", "!!", "!" (at word boundary or end)
            #"!{1,3}(?:\s|$)"#,
            // "p1", "p2", "p3"
            #"\bp[123]\b"#,
            // "high priority", "low priority", "high pri", "low pri", "med priority"
            #"\b(?:high|medium|med|low)\s+(?:priority|prio?)\b"#,
            // "#urgent", "#important"
            #"#(?:urgent|important)\b"#,
        ]
        return matchPatterns(patterns, in: text)
    }

    private func parsePriority(from token: String) -> String? {
        let lower = token.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)

        if lower.hasPrefix("!!!") || lower == "p1" || lower.contains("high") || lower.contains("urgent") { return "high" }
        if lower.hasPrefix("!!") || lower == "p2" || lower.contains("med") { return "medium" }
        if lower.hasPrefix("!") || lower == "p3" || lower.contains("low") { return "low" }
        if lower.contains("important") { return "high" }

        return nil
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ RECURRENCE MATCHING
    // └──────────────────────────────────────────────────────────────────────────

    private func recurrenceMatches(in text: String) -> [TokenMatch] {
        let dayPattern = Self.dayNames
        let patterns: [String] = [
            // "every monday", "every tue"
            "\\bevery\\s+" + dayPattern + "\\b",
            // "every day", "every week"
            #"\bevery\s+(?:day|week|other\s+day|other\s+week)\b"#,
            // "daily", "weekly", "biweekly"
            #"\b(?:daily|weekly|biweekly|bi-weekly)\b"#,
        ]
        return matchPatterns(patterns, in: text)
    }

    private func parseRecurrence(from token: String) -> String? {
        let lower = token.lowercased().trimmingCharacters(in: .whitespaces)
        if lower == "daily" || lower == "every day" { return "daily" }
        if lower == "weekly" || lower == "every week" { return "weekly" }
        if lower.contains("biweekly") || lower.contains("bi-weekly") || lower.contains("every other week") { return "biweekly" }
        if lower.contains("every other day") { return "every other day" }
        if lower.hasPrefix("every ") {
            return lower // "every monday", etc.
        }
        return lower
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ RESOLVE FROM MATCHES
    // └──────────────────────────────────────────────────────────────────────────

    private func resolveTime(from text: String, matches: [(range: Range<String.Index>, type: TokenType, order: Int)]) -> (hour: Int, minute: Int)? {
        guard let timeMatch = matches.first(where: { $0.type == .time }) else { return nil }
        return parseTime(from: String(text[timeMatch.range]))
    }

    private func resolveTimeRange(from text: String, matches: [(range: Range<String.Index>, type: TokenType, order: Int)]) -> (start: (hour: Int, minute: Int), end: (hour: Int, minute: Int))? {
        guard let rangeMatch = matches.first(where: { $0.type == .timeRange }) else { return nil }
        return parseTimeRange(from: String(text[rangeMatch.range]))
    }

    private func resolveDuration(from text: String, matches: [(range: Range<String.Index>, type: TokenType, order: Int)]) -> Int? {
        guard let durMatch = matches.first(where: { $0.type == .duration }) else { return nil }
        return parseDurationMinutes(from: String(text[durMatch.range]))
    }

    private func resolvePriority(from text: String, matches: [(range: Range<String.Index>, type: TokenType, order: Int)]) -> String? {
        guard let match = matches.first(where: { $0.type == .priority }) else { return nil }
        return parsePriority(from: String(text[match.range]))
    }

    private func resolveRecurrence(from text: String, matches: [(range: Range<String.Index>, type: TokenType, order: Int)]) -> String? {
        guard let match = matches.first(where: { $0.type == .recurrence }) else { return nil }
        return parseRecurrence(from: String(text[match.range]))
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ CLEANED TITLE
    // └──────────────────────────────────────────────────────────────────────────

    private func buildCleanedTitle(from text: String, matches: [(range: Range<String.Index>, type: TokenType, order: Int)]) -> String {
        guard !matches.isEmpty else { return text.trimmingCharacters(in: .whitespaces) }

        // Remove matched ranges from right to left to preserve indices
        var result = text
        let sortedDesc = matches.sorted { $0.range.lowerBound > $1.range.lowerBound }
        for m in sortedDesc {
            result.removeSubrange(m.range)
        }

        // Collapse multiple spaces and trim
        result = result.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)

        // Remove orphaned prepositions / connectors left over after stripping
        let orphans = ["for", "from", "to", "on", "by", "at", "due", "until", "til", "till", "between", "and", "before"]
        // Trailing
        for orphan in orphans {
            let suffix = " " + orphan
            while result.lowercased().hasSuffix(suffix) {
                result = String(result.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        // Leading
        for orphan in orphans {
            let prefix = orphan + " "
            while result.lowercased().hasPrefix(prefix) {
                result = String(result.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }

        return result
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ NON-ENGLISH LANGUAGES
    // └──────────────────────────────────────────────────────────────────────────
    //
    // Each rule resolves its own value, and each pattern consumes its preposition
    // ("à 15h", "um 15 Uhr", "a las 3", "am Montag") so the title stays clean.
    // Anything ambiguous is left unparsed: a task saved exactly as typed beats one
    // moved to the wrong day or turned into a 15-hour block.

    private enum Language: Equatable {
        case english, french, spanish, portuguese, german, dutch, other

        init(code: String) {
            let base = code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
            switch base {
            case "en": self = .english
            case "fr": self = .french
            case "es": self = .spanish
            case "pt": self = .portuguese
            case "de": self = .german
            case "nl": self = .dutch
            default: self = .other
            }
        }
    }

    private enum Resolved {
        case date(Date)
        case time(hour: Int, minute: Int)
        case timeRange(start: (hour: Int, minute: Int), end: (hour: Int, minute: Int))
        case duration(Int)
        case priority(String)

        var type: TokenType {
            switch self {
            case .date: .date
            case .time: .time
            case .timeRange: .timeRange
            case .duration: .duration
            case .priority: .priority
            }
        }
    }

    private struct Rule {
        let pattern: String
        let resolve: (RuleMatch) -> Resolved?
    }

    private struct RuleMatch {
        let text: String
        let pattern: String
        let result: NSTextCheckingResult

        var matched: String {
            Range(result.range, in: text).map { String(text[$0]) } ?? ""
        }

        /// A named group's text; nil when the pattern has no such group or it didn't take part.
        subscript(_ name: String) -> String? {
            guard pattern.contains("(?<\(name)>") else { return nil }
            let r = result.range(withName: name)
            guard r.location != NSNotFound, let range = Range(r, in: text) else { return nil }
            return String(text[range])
        }
    }

    private func parseLocalized(_ text: String, baseDate: Date) -> ParsedTaskInput {
        let languageRules = localizedRules(baseDate: baseDate)
        // Earlier rules win overlaps: ranges, then times, durations, dates, priority.
        let rules = languageRules.ranges + neutralRangeRules() + languageRules.rest + neutralRules(baseDate: baseDate)

        var found: [(range: Range<String.Index>, value: Resolved)] = []
        for rule in rules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: .caseInsensitive) else {
                assertionFailure("Invalid task pattern: \(rule.pattern)")
                continue
            }
            for result in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(result.range, in: text),
                      !found.contains(where: { overlapsRanges($0.range, range) }),
                      let value = rule.resolve(RuleMatch(text: text, pattern: rule.pattern, result: result)) else { continue }
                found.append((range, value))
            }
        }
        found.sort { $0.range.lowerBound < $1.range.lowerBound }

        // Like the English path: the first token of each kind wins.
        var date: Date?
        var time: (hour: Int, minute: Int)?
        var range: (start: (hour: Int, minute: Int), end: (hour: Int, minute: Int))?
        var duration: Int?
        var priority: String?
        for item in found {
            switch item.value {
            case .date(let d): if date == nil { date = d }
            case .time(let h, let m): if time == nil { time = (h, m) }
            case .timeRange(let s, let e): if range == nil { range = (s, e) }
            case .duration(let mins): if duration == nil { duration = mins }
            case .priority(let p): if priority == nil { priority = p }
            }
        }
        let start = range?.start ?? time

        var cleaned = text
        for item in found.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            cleaned.removeSubrange(item.range)
        }
        cleaned = cleaned.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        cleaned = cleaned.trimmingCharacters(in: found.isEmpty ? .whitespaces : Self.titleEdgeTrim)

        return ParsedTaskInput(
            cleanedTitle: cleaned,
            date: date,
            time: start,
            endTime: range?.end,
            durationMinutes: duration ?? computeRangeDuration(start: start, end: range?.end),
            priority: priority,
            recurrence: nil,
            highlights: found.map { (range: $0.range, type: $0.value.type) }
        )
    }

    /// Whitespace and the separators left dangling once a token is cut ("Devoir, demain").
    private static let titleEdgeTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:-–—"))

    private func localizedRules(baseDate: Date) -> (ranges: [Rule], rest: [Rule]) {
        switch language {
        case .french: return frenchRules(baseDate)
        case .spanish: return spanishRules(baseDate)
        case .portuguese: return portugueseRules(baseDate)
        case .german: return germanRules(baseDate)
        case .dutch: return dutchRules(baseDate)
        case .english, .other: return ([], [])
        }
    }

    // MARK: Language-neutral rules (every language)

    private func neutralRangeRules() -> [Rule] {
        // "15:00-16:30"
        [clockRange(#"\b(?<h1>\d{1,2}):(?<m1>\d{2})\s?[-–]\s?(?<h2>\d{1,2}):(?<m2>\d{2})\b"#)]
    }

    private func neutralRules(baseDate: Date) -> [Rule] {
        [
            // "15:00", "9:30"
            clock(#"\b(?<h>\d{1,2}):(?<m>\d{2})\b"#),
            // "2026-03-15"
            Rule(pattern: #"\b\d{4}-\d{2}-\d{2}\b"#) { m in
                parseISODate(m.matched, baseDate: baseDate).map(Resolved.date)
            },
            // "15/3", "3/15/26" in the locale's own order
            Rule(pattern: #"\b\d{1,2}/\d{1,2}(?:/\d{2,4})?\b"#) { m in
                parseSlashDate(m.matched, baseDate: baseDate).map(Resolved.date)
            },
            // "!!!", "p1", "#urgent"
            Rule(pattern: #"!{1,3}(?:\s|$)"#) { m in parsePriority(from: m.matched).map(Resolved.priority) },
            Rule(pattern: #"\bp[123]\b"#) { m in parsePriority(from: m.matched).map(Resolved.priority) },
            Rule(pattern: #"#(?:urgent|important)\b"#) { m in parsePriority(from: m.matched).map(Resolved.priority) },
        ]
    }

    // MARK: French

    private func frenchRules(_ base: Date) -> (ranges: [Rule], rest: [Rule]) {
        let hourH = #"(?<h>\d{1,2})\s?h(?<m>\d{2})?"#
        let ranges = [
            // "de 14h à 16h", "14h-15h30", "14:00 à 16:00"
            clockRange(#"\b(?:de\s+)?(?<h1>\d{1,2})(?:h|:)(?<m1>\d{2})?\s?(?:-|–|à|a)\s?(?<h2>\d{1,2})(?:h|:)(?<m2>\d{2})?\b"#),
        ]
        let rest = [
            // "à 15h", "vers 8h30", "avant 18h", "à 15:30", "à 15 heures"
            clock(#"\b(?:à|vers|dès|avant|jusqu['’]à)\s+"# + hourH + #"\b"#),
            clock(#"\b(?:à|vers|dès|avant|jusqu['’]à)\s+(?<h>\d{1,2}):(?<m>\d{2})\b"#),
            clock(#"\b(?:à|vers|dès|avant|jusqu['’]à)\s+(?<h>\d{1,2})\s+heures?\b"#),
            // Unaccented "a 15h": "a" is also "has" ("il a 2h de cours"), so only from 7h.
            clock(#"\ba\s+"# + hourH + #"\b"#, minHour: 7),
            fixedTime(#"\b(?:à|a|vers)\s+midi\b"#, hour: 12),
            fixedTime(#"\b(?:à|a|vers)\s+minuit\b"#, hour: 0),
            // "pendant 8h", "1,5h", then bare "2h" / "1h30" / "15h" / "15 heures"
            duration(#"\bpendant\s+(?<n>\d{1,2}(?:[.,]\d)?)\s?(?:h|heures?)\b"#, minutesPerUnit: 60),
            duration(#"\b(?<n>\d{1,2}[.,]\d)\s?(?:h|heures?)\b"#, minutesPerUnit: 60),
            hourNotation(#"\b"# + hourH + #"(?:\s?(?:min|mn))?\b"#),
            hourNotation(#"\b(?<h>\d{1,2})\s+heures?\b"#),
            duration(#"\b(?:pendant\s+)?(?<n>\d{1,3})\s?(?:minutes?|mins?|mn)\b"#, minutesPerUnit: 1),
            dayOffset(#"\b(?:(?:pour|d['’]ici)\s+)?apr[èe]s[-\s]demain\b"#, days: 2, base),
            dayOffset(#"\b(?:(?:pour|d['’]ici|dès)\s+)?demain\b"#, days: 1, base),
            dayOffset(#"\b(?:pour\s+)?aujourd['’]hui\b"#, days: 0, base),
            dayOffset(#"\bce\s+soir\b"#, days: 0, base),
            // "lundi", "le lundi", "pour lundi", "lundi prochain"; not "chaque lundi"
            weekday({ #"(?<!chaque\s)\b(?:(?:pour|avant|dès|le|ce|d['’]ici)\s+){0,2}"# + $0 + #"(?:\s+prochain)?\b"# }, [
                "lundi": 2, "mardi": 3, "mercredi": 4, "jeudi": 5, "vendredi": 6, "samedi": 7, "dimanche": 1,
            ], base),
            // "15 mars", "le 1er avril", "pour le 3 juin 2027"
            monthDay({ #"\b(?:(?:pour|avant|le|dès|d['’]ici)\s+){0,2}(?<d>\d{1,2})(?:er)?\s+"# + $0 + #"(?:\s+(?<y>\d{4}))?\b"# }, [
                "janvier": 1, "février": 2, "fevrier": 2, "mars": 3, "avril": 4, "mai": 5, "juin": 6,
                "juillet": 7, "août": 8, "aout": 8, "septembre": 9, "octobre": 10, "novembre": 11,
                "décembre": 12, "decembre": 12,
            ], base),
            // "dans 3 jours", "dans une semaine"
            relative(#"\bdans\s+(?<n>\d{1,3}|une?)\s+(?<unit>jours?|semaines?)\b"#, weekUnit: "sem", base),
        ]
        return (ranges, rest)
    }

    // MARK: Spanish

    private func spanishRules(_ base: Date) -> (ranges: [Rule], rest: [Rule]) {
        let ranges = [
            // "de 15h a 17h", "de 15:00 a 17:00", "15h-17h" (a bare "3 a 5" is a chapter range, not a time)
            clockRange(#"\b(?:de\s+)?(?:las?\s+)?(?<h1>\d{1,2})(?:h|:)(?<m1>\d{2})?\s?(?:-|–|a)\s?(?:las?\s+)?(?<h2>\d{1,2})(?:h|:)(?<m2>\d{2})?\b"#),
        ]
        let rest = [
            // "a las 3", "a la 1", "a las 15:30", "a las 3 y media", "a las 9 de la mañana"
            clock(#"\ba\s+las?\s+(?<h>\d{1,2})(?:(?::|h)(?<m>\d{2})|\s?h)?(?:\s+(?<half>y\s+(?:media|cuarto)))?(?:\s+de\s+la\s+(?<mer>ma[ñn]ana|tarde|noche))?\b"#),
            fixedTime(#"\b(?:al|a)\s+mediod[íi]a\b"#, hour: 12),
            fixedTime(#"\ba\s+(?:la\s+)?medianoche\b"#, hour: 0),
            // "durante 8h", "1,5h", then bare "2h" / "15h30"
            duration(#"\bdurante\s+(?<n>\d{1,2}(?:[.,]\d)?)\s?h\b"#, minutesPerUnit: 60),
            duration(#"\b(?<n>\d{1,2}[.,]\d)\s?h\b"#, minutesPerUnit: 60),
            hourNotation(#"\b(?<h>\d{1,2})\s?h(?<m>\d{2})?(?:\s?min)?\b"#),
            duration(#"\b(?:durante\s+)?(?<n>\d{1,2}(?:[.,]\d)?)\s?(?:horas?|hrs?)\b"#, minutesPerUnit: 60),
            duration(#"\b(?:durante\s+)?(?<n>\d{1,3})\s?(?:minutos?|mins?)\b"#, minutesPerUnit: 1),
            dayOffset(#"\b(?:(?:para|hasta)\s+)?pasado\s+ma[ñn]ana\b"#, days: 2, base),
            // "mañana" is also "morning": not after "la"/"las" ("por la mañana")
            dayOffset(#"(?<!la\s)(?<!las\s)\b(?:(?:para|hasta)\s+)?ma[ñn]ana\b"#, days: 1, base),
            dayOffset(#"\b(?:para\s+)?hoy\b"#, days: 0, base),
            dayOffset(#"\besta\s+noche\b"#, days: 0, base),
            // "el lunes", "hasta el viernes", "el próximo martes"; not "los lunes" / "cada lunes"
            weekday({ #"(?<!los\s)(?<!cada\s)\b(?:(?:para|hasta|el|este|pr[óo]ximo)\s+){0,2}"# + $0 + #"(?:\s+que\s+viene)?\b"# }, [
                "lunes": 2, "martes": 3, "miércoles": 4, "miercoles": 4, "jueves": 5, "viernes": 6,
                "sábado": 7, "sabado": 7, "domingo": 1,
            ], base),
            // "15 de marzo", "el 3 de junio de 2027"
            monthDay({ #"\b(?:(?:para|hasta|el)\s+){0,2}(?<d>\d{1,2})\s+de\s+"# + $0 + #"(?:\s+de\s+(?<y>\d{4}))?\b"# }, [
                "enero": 1, "febrero": 2, "marzo": 3, "abril": 4, "mayo": 5, "junio": 6, "julio": 7,
                "agosto": 8, "septiembre": 9, "setiembre": 9, "octubre": 10, "noviembre": 11, "diciembre": 12,
            ], base),
            // "en 3 días", "dentro de una semana"
            relative(#"\b(?:en|dentro\s+de)\s+(?<n>\d{1,3}|una?)\s+(?<unit>d[íi]as?|semanas?)\b"#, weekUnit: "sem", base),
        ]
        return (ranges, rest)
    }

    // MARK: Portuguese

    private func portugueseRules(_ base: Date) -> (ranges: [Rule], rest: [Rule]) {
        let ranges = [
            // "das 14h às 16h", "de 14:00 a 16:00", "14h-16h"
            clockRange(#"\b(?:d[ae]s?\s+)?(?<h1>\d{1,2})(?:h|:)(?<m1>\d{2})?\s?(?:-|–|às|as|a|até)\s?(?<h2>\d{1,2})(?:h|:)(?<m2>\d{2})?\b"#),
        ]
        let rest = [
            // "às 15h", "às 3", "às 15:30", "às 3 e meia", "às 9 da manhã"
            clock(#"\b(?:até\s+)?(?:às|à)\s+(?<h>\d{1,2})(?:(?::|h)(?<m>\d{2})|\s?h)?(?:\s+(?<half>e\s+meia))?(?:\s+(?:da|de)\s+(?<mer>manh[ãa]|tarde|noite))?\b"#),
            // "até 15h" (bare "até 3" is "up to 3"); unaccented "as 15h" ("as" is also "the")
            clock(#"\baté\s+(?<h>\d{1,2})(?::|h)(?<m>\d{2})?\b"#),
            clock(#"\bas\s+(?<h>\d{1,2})(?::|h)(?<m>\d{2})?\b"#, minHour: 7),
            fixedTime(#"\b(?:ao|a)\s+meio[-\s]dia\b"#, hour: 12),
            fixedTime(#"\b(?:à|a)\s+meia[-\s]noite\b"#, hour: 0),
            // "durante 8h", "1,5h", then bare "2h" / "15h30"
            duration(#"\b(?:durante|por)\s+(?<n>\d{1,2}(?:[.,]\d)?)\s?h\b"#, minutesPerUnit: 60),
            duration(#"\b(?<n>\d{1,2}[.,]\d)\s?h\b"#, minutesPerUnit: 60),
            hourNotation(#"\b(?<h>\d{1,2})\s?h(?<m>\d{2})?(?:\s?min)?\b"#),
            duration(#"\b(?:(?:durante|por)\s+)?(?<n>\d{1,2}(?:[.,]\d)?)\s?(?:horas?|hrs?)\b"#, minutesPerUnit: 60),
            duration(#"\b(?:(?:durante|por)\s+)?(?<n>\d{1,3})\s?(?:minutos?|mins?)\b"#, minutesPerUnit: 1),
            dayOffset(#"\b(?:(?:para|até)\s+)?depois\s+de\s+amanh[ãa]\b"#, days: 2, base),
            dayOffset(#"\b(?:(?:para|até)\s+)?amanh[ãa]\b"#, days: 1, base),
            dayOffset(#"\b(?:para\s+)?hoje(?:\s+à\s+noite)?\b"#, days: 0, base),
            // "segunda-feira", "na sexta-feira": bare "segunda"/"quinta" are also "second"/"fifth"
            weekday({ #"(?<!toda\s)\b(?:(?:na|nesta|próxima|proxima|até|para)\s+){0,2}"# + $0 + #"[-\s]feira\b"# }, [
                "segunda": 2, "terça": 3, "terca": 3, "quarta": 4, "quinta": 5, "sexta": 6,
            ], base),
            weekday({ #"(?<!todo\s)\b(?:(?:no|neste|próximo|proximo|até|para)\s+){0,2}"# + $0 + #"\b"# }, [
                "sábado": 7, "sabado": 7, "domingo": 1,
            ], base),
            // "15 de março", "dia 3 de junho de 2027"
            monthDay({ #"\b(?:(?:para|até|no|dia)\s+){0,2}(?<d>\d{1,2})\s+de\s+"# + $0 + #"(?:\s+de\s+(?<y>\d{4}))?\b"# }, [
                "janeiro": 1, "fevereiro": 2, "março": 3, "marco": 3, "abril": 4, "maio": 5, "junho": 6,
                "julho": 7, "agosto": 8, "setembro": 9, "outubro": 10, "novembro": 11, "dezembro": 12,
            ], base),
            // "em 3 dias", "daqui a uma semana"
            relative(#"\b(?:em|daqui\s+a)\s+(?<n>\d{1,3}|uma?)\s+(?<unit>dias?|semanas?)\b"#, weekUnit: "sem", base),
        ]
        return (ranges, rest)
    }

    // MARK: German

    private func germanRules(_ base: Date) -> (ranges: [Rule], rest: [Rule]) {
        let ranges = [
            // "von 14 bis 16 Uhr", "14-16 Uhr", "14:00-15:30 Uhr" ("Kapitel 3 bis 5" has no "Uhr")
            clockRange(#"\bvon\s+(?<h1>\d{1,2})(?:[:.](?<m1>\d{2}))?(?:\s?uhr)?\s+bis\s+(?<h2>\d{1,2})(?:[:.](?<m2>\d{2}))?\s?uhr\b"#),
            clockRange(#"\b(?<h1>\d{1,2})(?:[:.](?<m1>\d{2}))?\s?[-–]\s?(?<h2>\d{1,2})(?:[:.](?<m2>\d{2}))?\s?uhr\b"#),
        ]
        let rest = [
            // "um 15 Uhr", "gegen 9.30 Uhr", "um 15:00", "15 Uhr" ("um 3 Punkte" has neither)
            clock(#"\b(?:um|gegen|ab|bis)\s+(?<h>\d{1,2})(?:[:.](?<m>\d{2}))?\s?uhr\b"#),
            clock(#"\b(?:um|gegen|ab|bis)\s+(?<h>\d{1,2})[:.](?<m>\d{2})\b"#),
            clock(#"\b(?<h>\d{1,2})(?:[:.](?<m>\d{2}))?\s?uhr\b"#),
            // "2 Stunden", "1,5 Std.", "2h", "30 Min."
            duration(#"\b(?:(?:für|fuer)\s+)?(?<n>\d{1,2}(?:[.,]\d)?)\s?(?:stunden|stunde|std\.?|h)(?!\w)"#, minutesPerUnit: 60),
            duration(#"\b(?:(?:für|fuer)\s+)?(?<n>\d{1,3})\s?(?:minuten|minute|min\.?)(?!\w)"#, minutesPerUnit: 1),
            dayOffset(#"\b(?:(?:bis|für|fuer|ab)\s+)?(?:übermorgen|uebermorgen)\b"#, days: 2, base),
            // "morgen" is also "morning": not "am/jeden/heute Morgen"
            dayOffset(#"(?<!am\s)(?<!jeden\s)(?<!heute\s)(?<!gestern\s)(?<!guten\s)\b(?:(?:bis|für|fuer|ab)\s+)?morgen(?:\s+(?:früh|frueh|vormittag|mittag|nachmittag|abend))?\b"#, days: 1, base),
            dayOffset(#"\b(?:(?:bis|für|fuer|ab)\s+)?heute(?:\s+(?:morgen|früh|frueh|vormittag|mittag|nachmittag|abend|nacht))?\b"#, days: 0, base),
            // "Montag", "am Montag", "bis nächsten Freitag"; not "jeden Montag" (and "montags" never matches)
            weekday({ #"(?<!jeden\s)\b(?:(?:am|bis|ab|für|fuer|zum|nächsten|nächster|naechsten|kommenden|diesen)\s+){0,2}"# + $0 + #"\b"# }, [
                "montag": 2, "dienstag": 3, "mittwoch": 4, "donnerstag": 5, "freitag": 6,
                "samstag": 7, "sonnabend": 7, "sonntag": 1,
            ], base),
            // "15. März", "bis zum 3. Juni 2027"
            monthDay({ #"\b(?:(?:am|bis|ab|für|fuer|zum)\s+){0,2}(?<d>\d{1,2})\.\s?"# + $0 + #"(?:\s+(?<y>\d{4}))?\b"# }, [
                "januar": 1, "jänner": 1, "februar": 2, "märz": 3, "maerz": 3, "april": 4, "mai": 5,
                "juni": 6, "juli": 7, "august": 8, "september": 9, "oktober": 10, "november": 11, "dezember": 12,
            ], base),
            // "in 3 Tagen", "in einer Woche"
            relative(#"\bin\s+(?<n>\d{1,3}|einer|einem)\s+(?<unit>tagen|tag|wochen|woche)\b"#, weekUnit: "woch", base),
        ]
        return (ranges, rest)
    }

    // MARK: Dutch

    private func dutchRules(_ base: Date) -> (ranges: [Rule], rest: [Rule]) {
        let ranges = [
            // "van 14 tot 16 uur", "14-16 uur"
            clockRange(#"\bvan\s+(?<h1>\d{1,2})(?:[:.](?<m1>\d{2}))?(?:\s?uur)?\s+tot\s+(?<h2>\d{1,2})(?:[:.](?<m2>\d{2}))?\s?uur\b"#),
            clockRange(#"\b(?<h1>\d{1,2})(?:[:.](?<m1>\d{2}))?\s?[-–]\s?(?<h2>\d{1,2})(?:[:.](?<m2>\d{2}))?\s?uur\b"#),
        ]
        let rest = [
            // "om 3 uur", "om 15.30 uur", "tot 15:00", "15u"
            clock(#"\b(?:om|tot|vanaf|rond)\s+(?<h>\d{1,2})(?:[:.](?<m>\d{2}))?\s?(?:uur|u)\b"#),
            clock(#"\b(?:om|tot|vanaf|rond)\s+(?<h>\d{1,2})[:.](?<m>\d{2})\b"#),
            // Bare "2 uur" is two hours, "15 uur" is 15:00; "8 uur" could be either.
            hourNotation(#"\b(?<h>\d{1,2})\s?(?:uur|u)\b"#, timeFrom: 13),
            duration(#"\b(?<n>\d{1,3})\s?(?:minuten|minuut|min)\b"#, minutesPerUnit: 1),
            dayOffset(#"\b(?:(?:voor|tot|vanaf)\s+)?overmorgen\b"#, days: 2, base),
            dayOffset(#"(?<!goede\s)(?<!goeie\s)(?<!elke\s)\b(?:(?:voor|tot|vanaf)\s+)?morgen(?:\s?(?:ochtend|middag|avond))?\b"#, days: 1, base),
            dayOffset(#"\b(?:(?:voor|tot)\s+)?(?:vandaag|vanavond|vanmiddag|vanmorgen|vanochtend)\b"#, days: 0, base),
            // "maandag", "op vrijdag", "volgende dinsdag"; not "elke maandag" (and "maandags" never matches)
            weekday({ #"(?<!elke\s)(?<!iedere\s)\b(?:(?:op|voor|tot|vanaf|volgende|komende|deze|aanstaande)\s+){0,2}"# + $0 + #"\b"# }, [
                "maandag": 2, "dinsdag": 3, "woensdag": 4, "donderdag": 5, "vrijdag": 6, "zaterdag": 7, "zondag": 1,
            ], base),
            // "15 maart", "op 3 juni 2027"
            monthDay({ #"\b(?:(?:op|voor|tot|vanaf)\s+){0,2}(?<d>\d{1,2})\s+"# + $0 + #"(?:\s+(?<y>\d{4}))?\b"# }, [
                "januari": 1, "februari": 2, "maart": 3, "april": 4, "mei": 5, "juni": 6, "juli": 7,
                "augustus": 8, "september": 9, "oktober": 10, "november": 11, "december": 12,
            ], base),
            // "over 3 dagen", "over een week"
            relative(#"\bover\s+(?<n>\d{1,3}|een)\s+(?<unit>dagen|dag|weken|week)\b"#, weekUnit: "we", base),
        ]
        return (ranges, rest)
    }

    // MARK: Rule builders

    /// A clock time from groups `h`, `m`, `half` ("y media" → :30, "y cuarto" → :15) and
    /// `mer` (a morning word → AM, any other → PM). `minHour` drops small hours after an
    /// ambiguous preposition.
    private func clock(_ pattern: String, minHour: Int = 0) -> Rule {
        Rule(pattern: pattern) { m in
            guard let hourDigits = m["h"], let hour = Int(hourDigits), hour >= minHour else { return nil }
            var minute = m["m"].flatMap { Int($0) } ?? 0
            if let half = m["half"]?.lowercased() { minute = half.contains("cuarto") ? 15 : 30 }
            let suffix = m["mer"].map { $0.lowercased().hasPrefix("ma") ? "am" : "pm" }
            return clockTime(hourDigits: hourDigits, minute: minute, suffix: suffix).map { .time(hour: $0.hour, minute: $0.minute) }
        }
    }

    /// A range from groups `h1`/`m1` and `h2`/`m2`.
    private func clockRange(_ pattern: String) -> Rule {
        Rule(pattern: pattern) { m in
            guard let h1 = m["h1"], let h2 = m["h2"],
                  let start = clockTime(hourDigits: h1, minute: m["m1"].flatMap { Int($0) } ?? 0, suffix: nil),
                  let end = clockTime(hourDigits: h2, minute: m["m2"].flatMap { Int($0) } ?? 0, suffix: nil)
            else { return nil }
            return .timeRange(start: start, end: end)
        }
    }

    /// 24-hour value; a single-digit 1–6 with no AM/PM word gets the same afternoon
    /// guess as English "at 3".
    private func clockTime(hourDigits: String, minute: Int, suffix: String?) -> (hour: Int, minute: Int)? {
        guard var hour = Int(hourDigits) else { return nil }
        switch suffix {
        case "pm": if hour < 12 { hour += 12 }
        case "am": if hour == 12 { hour = 0 }
        default: if hourDigits.count == 1 && (1...6).contains(hour) { hour += 12 }
        }
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return (hour, minute)
    }

    /// Bare "Nh" / "NhMM" (groups `h`, `m`): a duration up to 4 h ("Réviser 2h", "1h30"),
    /// a clock time from `timeFrom` ("Cours 8h30", "15h"); the hours between stay in the title.
    private func hourNotation(_ pattern: String, timeFrom: Int = 7) -> Rule {
        Rule(pattern: pattern) { m in
            guard let hour = m["h"].flatMap({ Int($0) }) else { return nil }
            let minute = m["m"].flatMap { Int($0) } ?? 0
            guard minute < 60 else { return nil }
            if hour <= 4 {
                let total = hour * 60 + minute
                return total > 0 ? .duration(total) : nil
            }
            return (timeFrom...23).contains(hour) ? .time(hour: hour, minute: minute) : nil
        }
    }

    /// A duration from group `n` (decimal comma or point), capped at 12 hours.
    private func duration(_ pattern: String, minutesPerUnit: Int) -> Rule {
        Rule(pattern: pattern) { m in
            guard let n = m["n"].flatMap({ Double($0.replacingOccurrences(of: ",", with: ".")) }) else { return nil }
            let total = Int(n * Double(minutesPerUnit))
            return (1...720).contains(total) ? .duration(total) : nil
        }
    }

    private func fixedTime(_ pattern: String, hour: Int, minute: Int = 0) -> Rule {
        Rule(pattern: pattern) { _ in .time(hour: hour, minute: minute) }
    }

    private func dayOffset(_ pattern: String, days: Int, _ baseDate: Date) -> Rule {
        Rule(pattern: pattern) { _ in
            calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: baseDate)).map(Resolved.date)
        }
    }

    /// The next occurrence of a weekday; `template` wraps the `day` group in its prepositions.
    private func weekday(_ template: (String) -> String, _ names: [String: Int], _ baseDate: Date) -> Rule {
        let alternation = names.keys.sorted { $0.count > $1.count }.joined(separator: "|")
        return Rule(pattern: template("(?<day>" + alternation + ")")) { m in
            guard let weekday = m["day"].flatMap({ names[$0.lowercased()] }) else { return nil }
            return nextOccurrence(of: weekday, after: baseDate, skipThisWeek: false).map(Resolved.date)
        }
    }

    /// Day number (group `d`) plus month name (group `mon`) and an optional year (group `y`).
    private func monthDay(_ template: (String) -> String, _ months: [String: Int], _ baseDate: Date) -> Rule {
        let alternation = months.keys.sorted { $0.count > $1.count }.joined(separator: "|")
        return Rule(pattern: template("(?<mon>" + alternation + ")")) { m in
            guard let day = m["d"].flatMap({ Int($0) }),
                  let month = m["mon"].flatMap({ months[$0.lowercased()] }) else { return nil }
            return resolveMonthDay(month: month, day: day, year: m["y"].flatMap { Int($0) }, baseDate: baseDate).map(Resolved.date)
        }
    }

    /// "in N days/weeks": group `n` is a number or the language's "a/one", group `unit`
    /// counts as weeks when it starts with `weekUnit`.
    private func relative(_ pattern: String, weekUnit: String, _ baseDate: Date) -> Rule {
        Rule(pattern: pattern) { m in
            guard let n = m["n"], let unit = m["unit"]?.lowercased() else { return nil }
            let count = Int(n) ?? 1
            let days = unit.hasPrefix(weekUnit) ? count * 7 : count
            guard (1...366).contains(days) else { return nil }
            return calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: baseDate)).map(Resolved.date)
        }
    }

    // ┌──────────────────────────────────────────────────────────────────────────
    // │ HELPERS
    // └──────────────────────────────────────────────────────────────────────────

    private func matchPatterns(_ patterns: [String], in text: String) -> [TokenMatch] {
        var results: [TokenMatch] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            let nsRange = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: nsRange) {
                guard let range = Range(match.range, in: text) else { continue }
                let value = String(text[range])
                if !results.contains(where: { overlapsRanges($0.range, range) }) {
                    results.append(TokenMatch(range: range, value: value))
                }
            }
        }
        return results
    }

    private func overlaps(_ range: Range<String.Index>, with existing: [(range: Range<String.Index>, type: TokenType, order: Int)]) -> Bool {
        existing.contains { overlapsRanges($0.range, range) }
    }

    private func overlapsRanges(_ a: Range<String.Index>, _ b: Range<String.Index>) -> Bool {
        a.lowerBound < b.upperBound && b.lowerBound < a.upperBound
    }
}
