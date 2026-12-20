import SwiftUI
import MonitorEngine
import UsageStore

/// A calendar of soft circles, each sized by that day's total and tinted by its busiest app,
/// with today gently pulsing. Clicking a day opens it in Day.
struct MonthView: View {
    @Environment(MonitorModel.self) private var model
    @State private var month = Calendar.current.dateInterval(of: .month, for: Date())!.start
    @State private var stored: UsageReport?
    @State private var comparison: Comparison?
    @State private var hovered: Date?

    private struct LoadKey: Equatable {
        let month: Date
        let version: Int
    }

    var body: some View {
        let calendar = Calendar.current
        let interval = calendar.dateInterval(of: .month, for: month)!
        let isCurrentMonth = interval.contains(Date())
        let dates = Self.dates(in: interval)
        let leading = (calendar.component(.weekday, from: interval.start) - calendar.firstWeekday + 7) % 7
        let report = (stored?.interval == interval ? stored : nil)?.adding(model.pending)
        let days = report?.groups ?? [:]
        let peak = max(1, days.values.map(\.total.bytes.total).max() ?? 1)
        let focus = hovered.map { days[$0] ?? UsageGroup() } ?? report?.all ?? UsageGroup()
        GeometryReader { geometry in
            let cell = min(69, (geometry.size.width - 306) / 7.55, (geometry.size.height - 130) / 6.25)
            VStack(spacing: 8) {
                HStack(spacing: 18) {
                    StepButton(symbol: "chevron.left") { step(-1) }
                    Text(month.formatted(.dateTime.month(.wide).year()))
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .frame(minWidth: 200)
                        .contentTransition(.opacity)
                    StepButton(symbol: "chevron.right") { step(1) }
                        .disabled(isCurrentMonth)
                }
                HStack(spacing: 20) {
                    summary(focus, isCurrentMonth: isCurrentMonth)
                        .frame(minWidth: 221, maxWidth: 295)
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(cell), spacing: 4), count: 7), spacing: 3) {
                        ForEach(Self.weekdayInitials(calendar), id: \.offset) { item in
                            Text(item.element)
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .foregroundStyle(Color.currentBlue)
                                .frame(height: 22)
                        }
                        ForEach(0..<leading, id: \.self) { _ in Color.clear.frame(height: cell) }
                        ForEach(dates, id: \.self) { date in
                            Button {
                                guard date <= Date() else { return }
                                model.shownDay = date
                                model.mainTab = .day
                            } label: {
                                DayCell(date: date, usage: days[date]?.total,
                                        color: days[date]?.ranked().first.map { model.visuals.color(for: $0.identity) } ?? .currentBlue,
                                        peak: peak, cell: cell, isToday: calendar.isDateInToday(date),
                                        isFuture: date > Date(), hovered: date == hovered)
                            }
                            .buttonStyle(.plain)
                            .allowsHitTesting(date <= Date())
                            .accessibilityHidden(date > Date())
                            .onHover { inside in hovered = inside && date <= Date() ? date : (hovered == date ? nil : hovered) }
                        }
                    }
                    .frame(width: cell * 7 + 24)
                    .padding(15)
                    .waterSurface(30, tint: .wavePurple)
                }
                .padding(.horizontal, 15)
                .frame(maxHeight: .infinity)
                .padding(.bottom, 28)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 7)
        }
        .task(id: LoadKey(month: month, version: model.dataVersion)) { await load(interval) }
        .onAppear {
            month = Calendar.current.dateInterval(of: .month, for: model.shownDay)!.start
        }
    }

    private func summary(_ group: UsageGroup, isCurrentMonth: Bool) -> some View {
        let label = hovered.map { $0.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()) }
        return VStack(spacing: 17) {
            BigNumberView(bytes: group.total.bytes.total,
                          caption: label ?? (isCurrentMonth ? "This month" : month.formatted(.dateTime.month(.wide))),
                          size: 51, group: group)
                .frame(minHeight: 144)
            DirectionTotals(bytes: group.total.bytes)
            if !group.total.hotspot.isZero {
                Button {
                    model.overviewPeriod = UsagePeriod(kind: .month, anchor: month)
                    model.overviewScope = .hotspot
                    model.mainTab = .apps
                } label: {
                    Label("Hotspot · \(FriendlyBytes.format(group.total.hotspot.total))", systemImage: "personalhotspot")
                }.buttonStyle(WaterButton())
            }
            Text(hovered == nil ? (comparison?.line(.all, pending: model.pending) ?? " ") : " ")
                .font(.system(size: 13, design: .rounded)).foregroundStyle(Color.softInk)
                .multilineTextAlignment(.center).frame(minHeight: 36)
        }
    }

    private func step(_ months: Int) {
        guard let next = Calendar.current.date(byAdding: .month, value: months, to: month), next <= Date() else { return }
        withAnimation(Theme.spring) { hovered = nil; comparison = nil; month = next }
    }

    private func load(_ interval: DateInterval) async {
        let period = UsagePeriod(kind: .month, anchor: interval.start)
        guard let result = await model.query({ db in
            try (db.report(in: interval, grouping: .day), Comparison.load(db: db, period: period))
        }) else { return }
        stored = result.0
        comparison = result.1
    }

    static func dates(in interval: DateInterval) -> [Date] {
        let calendar = Calendar.current
        var dates: [Date] = []
        var date = interval.start
        while date < interval.end {
            dates.append(date)
            date = calendar.date(byAdding: .day, value: 1, to: date)!
        }
        return dates
    }

    static func weekdayInitials(_ calendar: Calendar) -> [(offset: Int, element: String)] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let start = calendar.firstWeekday - 1
        return Array((symbols[start...] + symbols[..<start]).enumerated())
    }
}

private struct DayCell: View {
    let date: Date
    let usage: Traffic?
    let color: Color
    let peak: UInt64
    let cell: CGFloat
    let isToday: Bool
    let isFuture: Bool
    let hovered: Bool

    var body: some View {
        let area = cell - 18
        let total = usage?.bytes.total ?? 0
        let diameter = total > 0 ? 9 + (area - 9) * CGFloat((Double(total) / Double(peak)).squareRoot()) : 0
        VStack(spacing: 1) {
            ZStack {
                if total > 0 {
                    Circle()
                        .fill(RadialGradient(colors: [color.uploadShade(), color, color.opacity(0.54)], center: .init(x: 0.35, y: 0.27),
                                             startRadius: 0, endRadius: diameter * 0.7))
                        .frame(width: diameter, height: diameter)
                        .overlay(Circle().strokeBorder(.white.opacity(0.27), lineWidth: 0.8))
                        .shadow(color: color.opacity(hovered ? 0.64 : 0.33), radius: 6, y: 2)
                        .scaleEffect(hovered ? 1.12 : 1)
                        .breathing(scale: 0.06, enabled: isToday)
                } else {
                    Circle()
                        .strokeBorder(Color.currentBlue.opacity(isFuture ? 0.16 : 0.38), lineWidth: 1)
                        .frame(width: 6, height: 6)
                }
            }
            .frame(width: cell, height: area)
            HStack(spacing: 2) {
                Text(date.formatted(.dateTime.day()))
                    .font(.system(size: 12, weight: isToday || hovered ? .bold : .medium, design: .rounded))
                    .foregroundStyle(isToday || hovered ? Color.lagoon : .softInk)
                    .opacity(isFuture ? 0.73 : 1)
                if let usage, !usage.hotspot.isZero {
                    Image(systemName: "personalhotspot")
                        .font(.system(size: 8))
                        .foregroundStyle(Color.violetInk)
                        .help("\(FriendlyBytes.detail(usage.hotspot.total)) over a hotspot")
                }
            }
            .frame(height: 14)
        }
        .frame(width: cell, height: cell)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.waveBlue.opacity(hovered ? 0.14 : 0)))
        .animation(.snappy(duration: 0.24), value: hovered)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(date.formatted(date: .complete, time: .omitted)), \(FriendlyBytes.format(total))")
    }
}
