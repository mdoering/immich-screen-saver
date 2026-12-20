import Foundation

/// Builds the info line text: date, place and distance from home, joined with " · ".
public struct InfoLineFormatter: Sendable {
    private let locale: Locale

    public init(locale: Locale = .current) {
        self.locale = locale
    }

    /// The line for a photo, or nil when it has neither a date nor a place.
    public func text(for metadata: PhotoMetadata, home: HomeLocation?) -> String? {
        let date = metadata.takenLocal.map(dateText)
        let place = placeText(for: metadata)
        guard date != nil || place != nil else { return nil }
        var parts = [date, place].compactMap { $0 }
        if let home, let latitude = metadata.latitude, let longitude = metadata.longitude {
            let meters = distanceMeters(
                fromLatitude: home.latitude, longitude: home.longitude, toLatitude: latitude, longitude: longitude)
            parts.append(distanceText(meters: meters))
        }
        return parts.joined(separator: " · ")
    }

    /// `takenLocal` is a wall-clock time encoded as UTC, so the style is pinned to UTC and never reads the machine
    /// zone. The calendar is the locale's, not the machine's.
    private func dateText(_ date: Date) -> String {
        let style = Date.FormatStyle(
            date: .long, time: .omitted, locale: locale, calendar: locale.calendar,
            timeZone: TimeZone(secondsFromGMT: 0)!)
        return date.formatted(style)
    }

    private func placeText(for metadata: PhotoMetadata) -> String? {
        let country = metadata.country.flatMap(nonEmpty)
        let locality = metadata.city.flatMap(nonEmpty) ?? metadata.state.flatMap(nonEmpty)
        let parts = [locality, country].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func distanceText(meters: Double) -> String {
        Measurement(value: meters, unit: UnitLength.meters).formatted(
            .measurement(
                width: .abbreviated, usage: .road,
                numberFormatStyle: .number.precision(.fractionLength(0))
            ).locale(locale))
    }

    private func nonEmpty(_ string: String) -> String? {
        string.isEmpty ? nil : string
    }
}
