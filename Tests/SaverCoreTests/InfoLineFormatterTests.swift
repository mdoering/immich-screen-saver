import Foundation
import Testing
@testable import SaverCore

private let berlin = HomeLocation(latitude: 52.52, longitude: 13.405, label: "Berlin")

private func utc(_ iso: String) -> Date {
    ISO8601DateFormatter().date(from: iso)!
}

private func metadata(
    taken: Date? = utc("2019-08-14T12:00:00Z"), city: String? = "Lisbon", state: String? = nil,
    country: String? = "Portugal", latitude: Double? = 38.7223, longitude: Double? = -9.1393
) -> PhotoMetadata {
    PhotoMetadata(
        id: "a", sourceKey: "k", takenLocal: taken, city: city, state: state, country: country,
        latitude: latitude, longitude: longitude, pixelWidth: 100, pixelHeight: 100, faces: [])
}

@Suite struct InfoLineFormatterTests {
    @Test func infoLineEnglish() {
        let formatter = InfoLineFormatter(locale: Locale(identifier: "en_US"))
        let text = formatter.text(for: metadata(), home: berlin)
        let parts = text?.components(separatedBy: " · ")
        #expect(parts?.count == 3)
        #expect(parts?[0] == "August 14, 2019")
        #expect(parts?[1] == "Lisbon, Portugal")
        #expect(parts?[2] == "1,437 mi")
    }

    /// The date follows the formatter's locale, calendar included, not the machine's calendar.
    @Test func dateUsesTheLocalesCalendar() {
        let buddhist = InfoLineFormatter(locale: Locale(identifier: "th_TH"))
        #expect(buddhist.text(for: metadata(), home: nil)?.contains("2562") == true, "2019 is 2562 BE")
        let gregorian = InfoLineFormatter(locale: Locale(identifier: "en_US@calendar=gregorian"))
        #expect(gregorian.text(for: metadata(), home: nil)?.hasPrefix("August 14, 2019") == true)
    }

    @Test func infoLineGermanUsesKilometres() {
        let formatter = InfoLineFormatter(locale: Locale(identifier: "de_DE"))
        let text = formatter.text(for: metadata(), home: berlin) ?? ""
        #expect(text.contains("14. August 2019"))
        #expect(text.contains("km"))
    }

    @Test func infoLineWithoutGPSShowsOnlyDate() {
        let formatter = InfoLineFormatter(locale: Locale(identifier: "en_US"))
        let text = formatter.text(
            for: metadata(city: nil, country: nil, latitude: nil, longitude: nil), home: berlin)
        #expect(text == "August 14, 2019")
    }

    @Test func infoLineWithoutHomeHasNoDistance() {
        let formatter = InfoLineFormatter(locale: Locale(identifier: "en_US"))
        #expect(formatter.text(for: metadata(), home: nil) == "August 14, 2019 · Lisbon, Portugal")
    }

    @Test func infoLinePlaceFallsBackToStateThenCountry() {
        let formatter = InfoLineFormatter(locale: Locale(identifier: "en_US"))
        let state = metadata(taken: nil, city: nil, state: "Bavaria", country: "Germany")
        #expect(formatter.text(for: state, home: nil) == "Bavaria, Germany")
        let country = metadata(taken: nil, city: nil, state: nil, country: "Germany")
        #expect(formatter.text(for: country, home: nil) == "Germany")
    }

    @Test func infoLineIsNilWithoutDateAndPlace() {
        let formatter = InfoLineFormatter(locale: Locale(identifier: "en_US"))
        let bare = metadata(taken: nil, city: nil, state: nil, country: nil)
        #expect(formatter.text(for: bare, home: berlin) == nil)
    }

    @Test func infoLineUsesWallClockDateNotMachineTimeZone() {
        // 23:30 wall clock on Aug 14, stored as UTC. Auckland (UTC+12) would roll it over to Aug 15.
        let taken = utc("2019-08-14T23:30:00Z")
        let formatter = InfoLineFormatter(locale: Locale(identifier: "en_US"))
        let text = formatter.text(
            for: metadata(taken: taken, city: nil, country: nil, latitude: nil, longitude: nil), home: nil)
        #expect(text == "August 14, 2019")
        // The same instant is on Aug 15 in Auckland, so a formatter reading that zone would differ.
        var auckland = Date.FormatStyle(date: .long, time: .omitted, locale: Locale(identifier: "en_US"))
        auckland.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        #expect(taken.formatted(auckland) == "August 15, 2019")
    }
}
