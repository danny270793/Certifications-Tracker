import Foundation
import Testing

@testable import CertsCore

@Suite struct HoursFormatTests {
  @Test func writesHoursAndMinutes() {
    #expect(HoursFormat.text(1.0 + 40.0 / 60.0) == "1h40")
    #expect(HoursFormat.text(2) == "2h")
    #expect(HoursFormat.text(1.0 + 5.0 / 60.0) == "1h05")
    #expect(HoursFormat.text(10.5) == "10h30")
  }

  @Test func underAnHourIsJustMinutes() {
    #expect(HoursFormat.text(40.0 / 60.0) == "40 min")
    #expect(HoursFormat.text(0) == "0 min")
  }

  @Test func roundsToTheMinute() {
    // 1.7 hours is 1h42, not 1h40: the stored number decides.
    #expect(HoursFormat.text(1.7) == "1h42")
    #expect(HoursFormat.text(1.999) == "2h")
  }

  @Test func negativeHoursReadAsZero() {
    #expect(HoursFormat.text(-3) == "0 min")
  }

  @Test func readsTheWaysPeopleWriteIt() throws {
    let expected = 1.0 + 40.0 / 60.0
    for text in ["1h40", "1h 40", "1h40m", "1h40min", "1:40", "1H40", " 1h40 "] {
      let value = try #require(HoursFormat.parse(text), "\(text)")
      #expect(abs(value - expected) < 1e-9, "\(text)")
    }
  }

  @Test func readsWholeHoursMinutesAndDecimals() throws {
    #expect(HoursFormat.parse("2h") == 2)
    #expect(HoursFormat.parse("40min") == 40.0 / 60.0)
    #expect(HoursFormat.parse("40 m") == 40.0 / 60.0)
    #expect(HoursFormat.parse("1.7") == 1.7)
    #expect(HoursFormat.parse("1,7") == 1.7)
    #expect(HoursFormat.parse("3") == 3)
  }

  @Test func emptyIsZeroAndNonsenseIsRejected() {
    #expect(HoursFormat.parse("") == 0)
    #expect(HoursFormat.parse("   ") == 0)
    #expect(HoursFormat.parse("abc") == nil)
    #expect(HoursFormat.parse("1h75") == nil)
    #expect(HoursFormat.parse("-2") == nil)
    #expect(HoursFormat.parse("1h40x") == nil)
  }

  @Test func theEditorTextReadsBackAsTheSameHours() throws {
    for hours in [0.5, 1.0 + 40.0 / 60.0, 2.0, 12.25] {
      let back = try #require(HoursFormat.parse(HoursFormat.field(hours)))
      #expect(abs(back - hours) < 1.0 / 60.0 / 2.0)
    }
    #expect(HoursFormat.field(0) == "")
  }
}
