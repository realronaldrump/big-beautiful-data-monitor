import SwiftUI
import MonitorEngine
import UsageStore

/// The sheet always starts at the interval and network filter the person clicked.
struct AppDetailView: View {
    let selection: DetailSelection
    @Environment(MonitorModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var period: UsagePeriod
    @State private var scope: UsageScope
    @State private var selectedHour: Date?
    @State private var data: Detail?
    @State private var parent: UsagePeriod?
    @State private var hovered: Int?
    @State private var hoverDate: Date?

    init(selection: DetailSelection) {
        self.selection = selection
        _period = State(initialValue: selection.period)
        _scope = State(initialValue: selection.scope)
        _selectedHour = State(initialValue: selection.hour)
    }

    private struct Detail: Sendable {
        let report: UsageReport
        let period: UsagePeriod
        let first: Date?
        let comparison: Comparison?
        let busiest: PartOfDay?
    }

    private struct Key: Equatable {
        let version: Int
        let period: UsagePeriod
    }

    var body: some View {
        let identity = selection.identity
        let color = model.visuals.color(for: identity)
        let period = self.period
        let current = data?.period == period ? data : nil
        let report = current?.report.adding(model.pending)
        let selected = selectedHour.map { report?.groups[$0]?.total ?? Traffic() } ?? report?.all.total ?? Traffic()
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                ZStack {
                    HaloView(color: color, level: 0.55, diameter: 86)
                    AppIconView(identity: identity, size: 56)
                }.frame(width: 62, height: 62)
                VStack(alignment: .leading, spacing: 3) {
                    Text(identity.displayName).font(.system(size: 21, weight: .semibold, design: .rounded)).lineLimit(1)
                    if let explanation = identity.explanation {
                        Text(explanation).font(.caption).foregroundStyle(Color.softInk).fixedSize(horizontal: false, vertical: true)
                    } else if let report, let end = report.estimateEnd, !selected[scope].isZero,
                              selectedHour.map({ $0 >= (report.estimateStart ?? .distantPast) && $0 < end }) ?? true {
                        Text(estimateNote(until: end))
                            .font(.caption).foregroundStyle(Color.softInk).fixedSize(horizontal: false, vertical: true)
                    } else if let part = current?.busiest {
                        Text(part == .night ? "Usually busiest at night" : "Usually busiest in the \(part.rawValue)")
                            .font(.callout).foregroundStyle(Color.softInk)
                    }
                }
                Spacer(minLength: 0)
                Button("Done") { dismiss() }.buttonStyle(WaterButton(prominent: true)).keyboardShortcut(.defaultAction)
            }
            periodControls
            HStack(spacing: 18) {
                BigNumberView(bytes: selected[scope].total, caption: selectedHour?.distinctHour ?? scope.rawValue, size: 38, exact: true)
                    .frame(minWidth: 144)
                DirectionTotals(bytes: selected[scope])
            }
            ScopePicker(selection: $scope, total: selected)
            if let hour = selectedHour {
                Button("Show full day · \(hour.formatted(.dateTime.month().day()))") { selectedHour = nil }.buttonStyle(WaterButton())
            } else if let line = current?.comparison?.line(scope, pending: model.pending) {
                Text(line).font(.system(size: 12, design: .rounded)).foregroundStyle(Color.softInk)
            }
            if let report {
                history(report, color: color)
            } else {
                Spacer()
                if let warning = model.warning { Text(warning).foregroundStyle(Color.softInk) }
                else { ProgressView().controlSize(.small) }
                Spacer()
            }
        }
        .padding(24)
        .frame(width: 570, height: 560)
        .foregroundStyle(Color.deepInk)
        .background(WaterBackdrop(quiet: true))
        .onExitCommand { dismiss() }
        .task(id: Key(version: model.dataVersion, period: period)) {
            let key = identity.key
            let result = await model.query { db -> Detail in
                let first = try db.firstDay()
                let interval = period.interval(calendar: db.calendar, firstDay: first)
                let record = try db.app(withKey: key)
                return try Detail(report: db.report(in: interval, grouping: period.kind == .day ? .hour : .day, appKey: key),
                                  period: period, first: first, comparison: Comparison.load(db: db, period: period, key: key),
                                  busiest: record.flatMap { try db.busiestPartOfDay(forApp: $0.id) })
            }
            if let result { data = result }
        }
    }

    private func estimateNote(until end: Date) -> String {
        switch selection.identity.key {
        case "com.adobe.acc.AdobeCreativeCloud":
            "Includes estimated downloads matched to Creative Cloud’s installation log."
        case "system.help":
            "Includes estimated downloads matched to Mac Help activity."
        default:
            "Usage before \(end.formatted(date: .abbreviated, time: .shortened)) was estimated from backup times."
        }
    }

    private var periodControls: some View {
        let calendar = Calendar.current
        let previous = period.stepped(by: -1, calendar: calendar).flatMap { prior -> UsagePeriod? in
            if let first = data?.first, prior.interval(calendar: calendar).end <= first { return nil }
            return prior
        }
        let next = period.stepped(by: 1, calendar: calendar)
        return HStack(spacing: 16) {
            StepButton(symbol: "chevron.left") { if let previous { move(previous) } }.disabled(previous == nil)
            Menu {
                ForEach(UsagePeriod.Kind.allCases.filter { $0 != .custom }, id: \.self) { kind in
                    Button(kind.name) {
                        let anchor = selectedHour ?? period.anchor
                        move(UsagePeriod(kind: kind, anchor: min(Date(), anchor)))
                    }
                }
                Divider()
                Button("Today") { move(UsagePeriod(kind: .day)) }
                Button("Original selection") {
                    scope = selection.scope
                    move(selection.period)
                    selectedHour = selection.hour
                }
            } label: {
                Text(period.title(calendar: calendar)).font(.system(size: 15, weight: .medium, design: .rounded))
                    .frame(minWidth: 176)
            }.menuStyle(.button).buttonStyle(WaterButton()).fixedSize()
            StepButton(symbol: "chevron.right") { if let next { move(next) } }.disabled(next == nil)
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .leading) {
            if let parent {
                Button("Back") { move(parent) }.buttonStyle(WaterButton())
            }
        }
    }

    private func move(_ to: UsagePeriod) {
        hovered = nil
        parent = nil
        selectedHour = nil
        period = to
    }

    @ViewBuilder
    private func history(_ report: UsageReport, color: Color) -> some View {
        let daily = period.kind == .day
        let points = report.groups.keys.sorted().filter { !(report.groups[$0]?.total[scope].isZero ?? true) }
        let peak = max(1, points.compactMap { report.groups[$0]?.total[scope].total }.max() ?? 1)
        if points.isEmpty {
            Text("No recorded activity in this period").foregroundStyle(Color.softInk).frame(maxHeight: .infinity)
        } else {
            HStack(spacing: 14) {
                if daily {
                    let petals = report.petals(model: model, scope: scope)
                    DayRingView(petals: petals, diameter: 178, hovered: $hovered,
                                selected: petals.firstIndex { $0.start == selectedHour }) { index in
                        let date = petals[index].start
                        if points.contains(date) { selectedHour = selectedHour == date ? nil : date }
                    }
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(points, id: \.self) { date in
                                let bytes = report.groups[date]?.total[scope] ?? .zero
                                let label = daily ? date.distinctHour : date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
                                Button {
                                    if daily {
                                        selectedHour = selectedHour == date ? nil : date
                                    } else {
                                        parent = period
                                        period = UsagePeriod(kind: .day, anchor: date)
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(label).frame(width: daily ? 88 : 160, alignment: .leading)
                                        GeometryReader { g in
                                            Capsule().fill(color.opacity(0.72))
                                                .frame(width: max(3, g.size.width * Double(bytes.total) / Double(peak)))
                                        }.frame(height: 7)
                                        Text(FriendlyBytes.detail(bytes.total)).monospacedDigit().frame(width: 90, alignment: .trailing)
                                    }
                                    .font(.system(size: 13, design: .rounded))
                                    .padding(9).contentShape(Rectangle())
                                    .background(color.opacity(selectedHour == date ? 0.20 : (hoverDate == date ? 0.10 : 0)), in: RoundedRectangle(cornerRadius: 10))
                                }.buttonStyle(.plain)
                                .help("Downloaded \(FriendlyBytes.detail(bytes.down)) · Uploaded \(FriendlyBytes.detail(bytes.up))")
                                .onHover { inside in hoverDate = inside ? date : (hoverDate == date ? nil : hoverDate) }
                                .id(date)
                            }
                        }
                    }
                    .padding(6).waterSurface(18)
                    .onChange(of: selectedHour, initial: true) { _, selected in
                        if let selected { proxy.scrollTo(selected, anchor: .center) }
                    }
                }
            }
        }
    }
}
