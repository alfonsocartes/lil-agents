import Foundation

/// ISO 8601 parse used by provider response dates and token expiry fields.
/// Built fresh per call because `ISO8601DateFormatter` isn't `Sendable`.
/// Tries fractional seconds first, then without, then truncates sub-millisecond
/// RFC3339Nano fractional digits (e.g. Go's 9-digit nanoseconds) to 3 digits.
enum ISO8601Dates {
    static func parse(_ string: String?) -> Date? {
        guard let string else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) { return date }
        let withoutFractional = ISO8601DateFormatter()
        withoutFractional.formatOptions = [.withInternetDateTime]
        if let date = withoutFractional.date(from: string) { return date }
        guard let truncated = truncateFractionalSecondsToMilliseconds(string) else { return nil }
        return withFractional.date(from: truncated)
    }

    private static func truncateFractionalSecondsToMilliseconds(_ string: String) -> String? {
        guard let dot = string.firstIndex(of: ".") else { return nil }
        let fracStart = string.index(after: dot)
        var fracEnd = fracStart
        while fracEnd < string.endIndex, ("0"..."9").contains(string[fracEnd]) {
            fracEnd = string.index(after: fracEnd)
        }
        let digits = string[fracStart..<fracEnd]
        guard digits.count > 3 else { return nil }
        return String(string[..<fracStart]) + String(digits.prefix(3)) + String(string[fracEnd...])
    }
}
