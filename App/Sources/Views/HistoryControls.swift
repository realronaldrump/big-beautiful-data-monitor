import SwiftUI
import UsageStore
import MonitorEngine

struct DirectionTotals: View {
    let bytes: ByteCounts

    var body: some View {
        HStack(spacing: 22) {
            value("Downloaded", "arrow.down", bytes.down)
            value("Uploaded", "arrow.up", bytes.up)
        }
        .fixedSize()
    }

    private func value(_ title: String, _ symbol: String, _ amount: UInt64) -> some View {
        VStack(spacing: 3) {
            Label(title, systemImage: symbol).font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(symbol == "arrow.down" ? Color.lagoon : .violetInk)
            Text(FriendlyBytes.detail(amount)).font(.system(size: 17, weight: .medium, design: .rounded))
                .monospacedDigit().contentTransition(.numericText(value: Double(amount)))
        }
        .frame(minWidth: 110)
        .accessibilityElement(children: .combine)
    }
}

struct ScopePicker: View {
    @Binding var selection: UsageScope
    let total: Traffic

    var body: some View {
        WaveSwitch(selection: $selection, items: [
            .init(id: .all, name: "All data", symbol: "waveform.path"),
            .init(id: .hotspot, name: "Hotspot", symbol: "personalhotspot", value: FriendlyBytes.format(total.hotspot.total)),
            .init(id: .background, name: "While away", symbol: "moon.stars", value: FriendlyBytes.format(total.idle.total))
        ], small: true)
    }
}

struct Comparison: Sendable {
    let current: UsageReport
    let previous: UsageReport
    let label: String
    let through: Date?

    static func load(db: UsageDatabase, period: UsagePeriod, key: String? = nil, now: Date = Date()) throws -> Self? {
        guard let ranges = period.comparison(calendar: db.calendar, now: now),
              let first = try db.firstDay(), first <= ranges.previous.start else { return nil }
        let name = switch period.kind {
        case .day: "previous day"
        case .week: "previous week"
        case .month: "previous month"
        case .year: "previous year"
        case .custom: "previous range"
        case .allTime: ""
        }
        return try Self(current: db.report(in: ranges.current, appKey: key),
                        previous: db.report(in: ranges.previous, appKey: key),
                        label: name, through: ranges.current.end <= now && ranges.current.end < period.interval(calendar: db.calendar, now: now).end ? ranges.current.end : nil)
    }

    func line(_ scope: UsageScope, pending: [MinuteSummary]) -> String? {
        let a = current.adding(pending).all.total[scope].total
        let b = previous.adding(pending).all.total[scope].total
        guard b > 0 else { return nil }
        let change = a == b ? "Same as" : "\(FriendlyBytes.format(a > b ? a - b : b - a)) \(a > b ? "more" : "less") than"
        let time = through.map { " · through \($0.formatted(.dateTime.month(.abbreviated).day().hour()))" } ?? ""
        return "\(change) the \(label)\(time)"
    }
}

extension Date {
    var distinctHour: String {
        let calendar = Calendar.current
        let repeated = [-3600.0, 3600.0].contains { delta in
            let other = addingTimeInterval(delta)
            return calendar.isDate(other, inSameDayAs: self) && calendar.component(.hour, from: other) == calendar.component(.hour, from: self)
        }
        return repeated ? "\(hourName) \(calendar.timeZone.abbreviation(for: self) ?? "")" : hourName
    }
}
