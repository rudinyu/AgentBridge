import CoreFoundation
import Foundation

/// A run that failed because the account's subscription usage limit is used up.
public struct ProviderUsageLimit: Equatable, Sendable {
    public let provider: AgentProvider
    /// The CLI's own words, redacted and short.
    public let detail: String
    /// When the CLI said the limit resets; nil when it did not say, or not in a
    /// form that could be read with certainty.
    public let resetsAt: Date?

    public init(provider: AgentProvider, detail: String, resetsAt: Date?) {
        self.provider = provider
        self.detail = detail
        self.resetsAt = resetsAt
    }
}

/// Recognizes a used-up subscription limit in the output of a failed run. Give it
/// only failed runs of the subscription sign-in: a successful one can quote the
/// same words.
enum UsageLimitDetector {
    /// The time in a message has no seconds and the run takes a moment to end, so
    /// a reset this little in the past is the one that has just happened and not
    /// the same time tomorrow or next week.
    private static let justPassed: TimeInterval = 120
    /// The longest windows are weekly or monthly. Anything later was misread.
    private static let longestWait: TimeInterval = 35 * 24 * 60 * 60

    static func detect(
        provider: AgentProvider,
        standardOutput: Data,
        standardError: Data,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> ProviderUsageLimit? {
        let message: String
        if let reported = ProviderOutputParser.lastReportedError(provider: provider, standardOutput: standardOutput) {
            message = reported
        } else if let line = ProviderOutputParser.lastErrorOutputLine(standardError) {
            let prefix = ["Error: ", "ERROR: "].first(where: line.hasPrefix) ?? ""
            message = String(line.dropFirst(prefix.count))
        } else {
            return nil
        }
        guard isUsageLimit(message, provider: provider), let detail = ProviderOutputParser.sanitizedDetail(message) else { return nil }
        // The event has the exact time; the text has at best the minute.
        let resetsAt = (provider == .claude ? rejectedLimitReset(in: standardOutput, now: now) : nil)
            ?? resetTime(in: message, now: now, timeZone: timeZone)
        return ProviderUsageLimit(provider: provider, detail: detail, resetsAt: resetsAt)
    }

    /// Only the CLIs' own opening words count. Spend limits, budgets, credits,
    /// capacity and API rate limits read alike but do not come back at a reset.
    static func isUsageLimit(_ message: String, provider: AgentProvider) -> Bool {
        let pattern: String
        switch provider {
        case .codex: pattern = #"^\s*You['’]ve hit your usage limit\b"#
        // A capitalized word is a model name, as in "your Opus limit".
        case .claude: pattern = #"^\s*You['’]ve hit your (?:(?:session|weekly|usage|[A-Z][a-z]+) )?limit\b"#
        case .local: return false
        }
        return message.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: Reset time

    /// The reset of the last limit that rejected a request. The event alone says
    /// nothing about how the run ended, so it only adds the time.
    private static func rejectedLimitReset(in standardOutput: Data, now: Date) -> Date? {
        var reset: Date?
        for event in ProviderOutputParser.events(in: standardOutput) where event["type"] as? String == "rate_limit_event" {
            guard let info = event["rate_limit_info"] as? [String: Any], info["status"] as? String == "rejected" else { continue }
            reset = date(epoch: info["resetsAt"], now: now)
        }
        return reset
    }

    /// The unit is not documented. As seconds, 1e11 is the year 5138; as
    /// milliseconds it is 1973, so the size tells them apart.
    private static func date(epoch value: Any?, now: Date) -> Date? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let seconds = number.doubleValue >= 1e11 ? number.doubleValue / 1_000 : number.doubleValue
        return plausible(Date(timeIntervalSince1970: seconds), now: now)
    }

    private static func plausible(_ date: Date?, now: Date) -> Date? {
        guard let date, date.timeIntervalSince1970.isFinite,
              date >= now.addingTimeInterval(-justPassed), date <= now.addingTimeInterval(longestWait) else { return nil }
        return date
    }

    /// "resets 3:45pm", "resets Mon 12:00am (Asia/Taipei)", "try again at 3:45 PM."
    /// and "try again at Dec 25th, 2026 3:45 PM.". Anything else after the time
    /// could change what it means, so then nothing matches.
    private static let resetPattern = try! NSRegularExpression(
        pattern: #"\b(?:resets|try again at)\s+(?:at\s+)?"#
            + #"(?:(sun|mon|tue|wed|thu|fri|sat)[a-z]*,?\s+(?:at\s+)?"#
            + #"|(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\s+(\d{1,2})(?:st|nd|rd|th)?(?:,?\s+(\d{4}))?,?\s+(?:at\s+)?)?"#
            + #"(\d{1,2})(?::(\d{2}))?\s*([ap])m"#
            + #"\s*(?:\(([^)]*)\))?\s*(?:$|[.·])"#,
        options: [.caseInsensitive]
    )
    private static let weekdays = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    static func resetTime(in message: String, now: Date, timeZone: TimeZone) -> Date? {
        guard let match = resetPattern.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) else { return nil }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: message).map { message[$0].lowercased() }
        }
        guard let hour = group(5).flatMap(Int.init), (1...12).contains(hour),
              let minute = Int(group(6) ?? "0"), (0..<60).contains(minute) else { return nil }
        // The CLIs print Gregorian dates, whatever calendar the Mac uses.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        if let range = Range(match.range(at: 8), in: message) {
            // A zone that is named but unknown must not be read as the local one.
            guard let named = TimeZone(identifier: String(message[range])) else { return nil }
            calendar.timeZone = named
        }
        var wanted = DateComponents(hour: hour % 12 + (group(7) == "p" ? 12 : 0), minute: minute, second: 0)
        if let weekday = group(1) { wanted.weekday = weekdays.firstIndex(of: weekday).map { $0 + 1 } }
        if let month = group(2), let day = group(3).flatMap(Int.init) {
            wanted.month = months.firstIndex(of: month).map { $0 + 1 }
            wanted.day = day
            wanted.year = group(4).flatMap(Int.init)
            // 2028 is a leap year, for a February 29 given without its year.
            let dayOnly = DateComponents(year: wanted.year ?? 2028, month: wanted.month, day: day)
            guard dayOnly.isValidDate(in: calendar) else { return nil }
        }
        // The next such time from just before now. When the clocks go back, a time
        // occurs twice, and the earlier one may be over; when they go forward, a
        // skipped time becomes the first one after the gap.
        let start = now.addingTimeInterval(-justPassed)
        let next = [Calendar.RepeatedTimePolicy.first, .last].compactMap {
            calendar.nextDate(after: start, matching: wanted, matchingPolicy: .nextTime, repeatedTimePolicy: $0)
        }.min()
        return plausible(next, now: now)
    }
}
