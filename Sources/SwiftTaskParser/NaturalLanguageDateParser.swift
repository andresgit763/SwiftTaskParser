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

/// Regex-based parser that extracts dates, times, durations, priorities, and recurrence
/// from natural language text. Designed for fast, inline task capture.
public struct NaturalLanguageDateParser {

    private let calendar = Calendar.current

    public init() {}

    /// Parse the given text, resolving relative dates against `baseDate` (defaults to now).
    public func parse(_ text: String, baseDate: Date = Date()) -> ParsedTaskInput {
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
        for m in dateMatches(in: text) {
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
            totalMinutes += Int(value * 60)
        }

        // Minutes component: 45m, 30 minutes, 15 min
        if let minMatch = try? NSRegularExpression(pattern: #"(\d+)\s*(?:minutes?|mins?|m)\b"#, options: .caseInsensitive),
           let result = minMatch.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
           let numRange = Range(result.range(at: 1), in: cleaned),
           let value = Int(cleaned[numRange]) {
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

    private func dateMatches(in text: String) -> [TokenMatch] {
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
        return matchPatterns(patterns, in: text)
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
        let days = unit.hasPrefix("week") ? count * 7 : count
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

        // Detect locale: EU uses day/month, US uses month/day
        let usesEUFormat = Locale.current.language.region?.identifier != "US"
        let month = usesEUFormat ? second : first
        let day = usesEUFormat ? first : second
        guard month >= 1, month <= 12, day >= 1, day <= 31 else { return nil }

        var components = calendar.dateComponents([.year], from: baseDate)
        components.month = month
        components.day = day

        // If year provided: "3/15/26" or "3/15/2026"
        if parts.count == 3, let yearPart = Int(parts[2]) {
            components.year = yearPart < 100 ? 2000 + yearPart : yearPart
        }

        guard let resolved = calendar.date(from: components) else { return nil }

        if parts.count < 3 && resolved < calendar.startOfDay(for: baseDate) {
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
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        return calendar.date(from: components)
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
