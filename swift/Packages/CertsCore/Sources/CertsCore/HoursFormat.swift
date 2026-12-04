import Foundation

/// Hours of a course, written the way people say them: "1h40", "2h", "40 min".
public enum HoursFormat {
  /// "1h40" for 1.6667, "2h" for 2, "40 min" for 0.6667. Rounded to the minute.
  public static func text(_ hours: Double) -> String {
    let total = Int((max(0, hours) * 60).rounded())
    let h = total / 60
    let m = total % 60
    if h == 0 { return "\(m) min" }
    if m == 0 { return "\(h)h" }
    return "\(h)h" + String(format: "%02d", m)
  }

  /// What the editor shows for [hours]: nothing for 0, otherwise the same text as `text`.
  public static func field(_ hours: Double) -> String { hours == 0 ? "" : text(hours) }

  /// Reads what the user typed: "1h40", "1h 40", "1h40m", "1h", "1:40", "40min", or a decimal such as
  /// "1.7" or "1,7". Empty means 0. Nil when it is not hours (or the minutes are 60 or more).
  public static func parse(_ input: String) -> Double? {
    let text = input.trimmingCharacters(in: .whitespaces).lowercased()
    if text.isEmpty { return 0 }

    if let match = text.wholeMatch(of: /(\d{1,5})\s*(?:h|:)\s*(\d{1,2})?\s*(?:m|min)?/) {
      let hours = Double(match.1) ?? 0
      let minutes = match.2.flatMap { Double($0) } ?? 0
      guard minutes < 60 else { return nil }
      return hours + minutes / 60
    }
    if let match = text.wholeMatch(of: /(\d{1,6})\s*(?:m|min)/) {
      return (Double(match.1) ?? 0) / 60
    }
    guard let value = Double(text.replacingOccurrences(of: ",", with: ".")), value >= 0, value < 1_000_000 else {
      return nil
    }
    return value
  }
}
