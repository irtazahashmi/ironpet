import Foundation

/// The values of the form controls (`toggle`, `picker`, `datepicker`, `stepper`, `slider`) as they travel: always a string.
public enum DashboardControlValue {
    /// A number as the script reads it: `3`, not `3.0`.
    public static func format(_ number: Double) -> String {
        number == number.rounded() && abs(number) < 1e15 ? String(Int64(number)) : String(number)
    }

    /// The value one tap on + (`direction` 1) or - (`direction` -1) gives a stepper, or nil at the limit, where nothing is sent.
    public static func stepped(_ value: Double, direction: Int, min: Double?, max: Double?, step: Double?) -> Double? {
        let size = (step ?? 1) > 0 ? (step ?? 1) : 1
        // Round away the error of repeated 0.1 steps, so 0.1 + 0.2 shows 0.3.
        let next = ((value + Double(direction) * size) * 1e9).rounded() / 1e9
        if let min, next < min { return value > min ? min : nil }
        if let max, next > max { return value < max ? max : nil }
        return next
    }

    /// The date of an ISO `yyyy-MM-dd` string, in the current calendar's time zone, or nil.
    public static func date(_ iso: String?) -> Date? {
        guard let iso else { return nil }
        return formatter.date(from: iso)
    }

    public static func iso(_ date: Date) -> String { formatter.string(from: date) }

    private static var formatter: DateFormatter {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }
}
