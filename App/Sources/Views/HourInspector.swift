import SwiftUI
import MonitorEngine
import UsageStore

/// An hour stays selected by its actual start time, even on a 25-hour day.
struct HourInspector: View {
    let report: UsageReport
    let petals: [Petal]
    let hour: Date
    let select: (Date?) -> Void
    @Environment(MonitorModel.self) private var model
    @State private var hovered: Int?
    @State private var expanded: String?
    @State private var hoveredRow: String?

    var body: some View {
        let hours = report.groups.keys.sorted()
        let previous = hours.last { $0 < hour }
        let next = hours.first { $0 > hour }
        let group = report.groups[hour] ?? UsageGroup()
        let index = petals.firstIndex { $0.start == hour }
        VStack(spacing: 16) {
            HStack(spacing: 16) {
                StepButton(symbol: "chevron.left") { select(previous) }
                    .disabled(previous == nil).help("Previous recorded hour")
                Text(hour.distinctHour)
                    .font(.system(size: 16, weight: .medium, design: .rounded))
                    .frame(minWidth: 108)
                StepButton(symbol: "chevron.right") { select(next) }
                    .disabled(next == nil).help("Next recorded hour")
            }
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) {
                Button { select(nil) } label: { Label("All day", systemImage: "arrow.uturn.backward") }
                    .buttonStyle(WaterButton())
            }
            HStack(spacing: 20) {
                ZStack {
                    DayRingView(petals: petals, diameter: 274, hovered: $hovered, selected: index) { index in
                        let new = petals[index].start
                        if report.groups[new] != nil { select(new) }
                    }
                    BigNumberView(bytes: group.total.bytes.total, caption: "Recorded total", size: 29, exact: true)
                        .allowsHitTesting(false)
                }
                .frame(width: 274, height: 274)
                VStack(spacing: 14) {
                    DirectionTotals(bytes: group.total.bytes)
                    if group.sources.isEmpty {
                        Text("No data transferred").foregroundStyle(Color.softInk).frame(maxHeight: .infinity)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                ForEach(group.ranked()) { source in row(source) }
                            }.padding(5)
                        }
                        .id(hour)
                        .waterSurface(22)
                    }
                }.frame(minWidth: 310)
            }
            .frame(minHeight: 245, maxHeight: 345)
            observation
        }
        .padding(16)
        .frame(maxWidth: 774)
        .onExitCommand { select(nil) }
        .onChange(of: hour) { expanded = nil; hovered = nil }
    }

    private func row(_ source: SourceUsage) -> some View {
        let isOpen = expanded == source.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    model.showDetails(source.identity, period: UsagePeriod(kind: .day, anchor: hour), hour: hour)
                } label: {
                    HStack(spacing: 8) {
                        AppIconView(identity: source.identity, size: 24)
                        Text(source.identity.displayName).lineLimit(1)
                        Spacer(minLength: 2)
                        Text(FriendlyBytes.detail(source.traffic.bytes.total)).fontWeight(.medium).monospacedDigit()
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("View \(source.identity.displayName) history")
                Button {
                    withAnimation(.snappy) { expanded = isOpen ? nil : source.id }
                } label: {
                    Image(systemName: "chevron.down").rotationEffect(.degrees(isOpen ? 180 : 0))
                        .font(.caption).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(source.identity.displayName) downloads and uploads")
            }
            if isOpen {
                HStack(spacing: 18) {
                    Label(FriendlyBytes.detail(source.traffic.bytes.down), systemImage: "arrow.down")
                    Label(FriendlyBytes.detail(source.traffic.bytes.up), systemImage: "arrow.up")
                }
                .foregroundStyle(Color.currentBlue).monospacedDigit().padding(.leading, 32)
                if let explanation = source.identity.explanation {
                    Text(explanation).font(.caption).foregroundStyle(Color.softInk).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.system(size: 13, design: .rounded))
        .padding(.horizontal, 9).padding(.vertical, 7)
        .background(Color.waveBlue.opacity(isOpen ? 0.14 : (hoveredRow == source.id ? 0.085 : 0)), in: RoundedRectangle(cornerRadius: 12))
        .onHover { inside in hoveredRow = inside ? source.id : (hoveredRow == source.id ? nil : hoveredRow) }
        .animation(.easeOut(duration: 0.16), value: hoveredRow)
    }

    private var observation: some View {
        let interval = Calendar.current.dateInterval(of: .hour, for: hour)!
        let gaps = report.gaps.filter { $0.observed >= hour && $0.observed < interval.end }
        let minutes = report.minutes.filter { $0.key >= hour && $0.key < interval.end }
        return HStack(spacing: 12) {
            Image(systemName: gaps.isEmpty ? "clock" : "clock.arrow.circlepath").font(.title3).foregroundStyle(gaps.isEmpty ? Color.lagoon : .sunset)
                .frame(width: 36, height: 36)
                .background((gaps.isEmpty ? Color.lagoon : .sunset).opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                if let gap = gaps.max(by: { $0.bytes.total < $1.bytes.total }) {
                    let length = gap.observed.timeIntervalSince(gap.previous)
                    let units: Set<Duration.UnitsFormatStyle.Unit> = length < 60 ? [.seconds] : [.hours, .minutes]
                    let duration = Duration.seconds(length).formatted(.units(allowed: units, width: .abbreviated))
                    Text("\(FriendlyBytes.detail(gap.bytes.total)) logged at \(gap.observed.formatted(date: .omitted, time: .shortened)) after a gap")
                        .fontWeight(.medium)
                    Text("\(duration) since the previous reading · Exact transfer time unknown")
                        .foregroundStyle(Color.softInk)
                } else if let peak = minutes.max(by: { $0.value.total < $1.value.total }) {
                    Text("\(minutes.count) \(minutes.count == 1 ? "minute" : "minutes") recorded").fontWeight(.medium)
                    Text("Busiest minute · \(peak.key.formatted(date: .omitted, time: .shortened)) · \(FriendlyBytes.detail(peak.value.total))")
                        .foregroundStyle(Color.softInk)
                } else {
                    Text("Hourly history · Minute detail is kept for 30 days").foregroundStyle(Color.softInk)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 13, design: .rounded))
        .padding(14)
        .waterSurface(18, tint: gaps.isEmpty ? .waveCyan : .sunset)
    }
}
