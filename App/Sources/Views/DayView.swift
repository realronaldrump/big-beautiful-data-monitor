import SwiftUI
import MonitorEngine
import UsageStore

/// One day as a ring of hours, with today's total at the center and up to three Moments beneath.
struct DayView: View {
    @Environment(MonitorModel.self) private var model
    @State private var stored: UsageReport?
    @State private var moments: [Moment] = []
    @State private var hovered: Int?
    @State private var selected: Date?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("dismissedMoments") private var dismissedMoments = ""

    private struct LoadKey: Equatable {
        let day: Date
        let version: Int
    }

    var body: some View {
        let calendar = Calendar.current
        let interval = calendar.dateInterval(of: .day, for: model.shownDay)!
        let day = interval.start
        let isToday = calendar.isDateInToday(day)
        let current = stored?.interval == interval
        let report = (current ? stored! : UsageReport(interval, grouping: .hour)).adding(model.pending)
        let petals = report.petals(model: model)
        let dismissed = Set(dismissedMoments.split(separator: ",").map(String.init))
        let hasSelection = selected.map { report.groups[$0] != nil } == true
        GeometryReader { geometry in
            let ring = min(geometry.size.width * 0.465, geometry.size.height - 150, 426)
            VStack(spacing: 12) {
                header(day: day, isToday: isToday)
                if let selected, hasSelection {
                    HourInspector(report: report, petals: petals, hour: selected, select: select)
                        .transition(.opacity)
                } else {
                    HStack(spacing: 22) {
                        dial(report: report, petals: petals, ring: ring)
                        VStack(alignment: .leading, spacing: 16) {
                            if let top = report.all.leader() {
                                leadingApp(top, group: report.all, day: day)
                            } else if !report.all.unclear().isZero {
                                Label("Source unclear · \(FriendlyBytes.detail(report.all.unclear().total))", systemImage: "questionmark.circle")
                                    .foregroundStyle(Color.softInk)
                            }
                            if current {
                                MomentsView(moments: moments.filter { !dismissed.contains($0.id) }, dismiss: { moment in
                                    withAnimation(Theme.spring) {
                                        dismissedMoments = dismissed.union([moment.id]).sorted().joined(separator: ",")
                                    }
                                }, open: { open($0, on: day) })
                            }
                            if report.groups.isEmpty && current {
                                Label("No readings on this day", systemImage: "moon.stars").foregroundStyle(Color.softInk)
                            } else if let peak = report.groups.max(by: { $0.value.total.bytes.total < $1.value.total.bytes.total }) {
                                Button { select(peak.key) } label: {
                                    HStack {
                                        Text("Explore hours")
                                        Image(systemName: "arrow.right")
                                    }
                                }
                                .buttonStyle(WaterButton(prominent: true))
                            }
                        }
                        .frame(maxWidth: 384, alignment: .leading)
                    }
                    .frame(maxWidth: 880, maxHeight: .infinity)
                    .padding(.bottom, 26)
                    .transition(.opacity)
                }
                if hasSelection { Spacer(minLength: 0) }
            }
            .padding(.horizontal, 25)
            .padding(.top, 7)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onChange(of: day) { selected = nil; hovered = nil }
        .task(id: LoadKey(day: day, version: model.dataVersion)) {
            guard let loaded = await model.query({ db in
                try (db.report(in: interval, grouping: .hour), db.moments(for: day))
            }) else { return }
            stored = loaded.0
            moments = loaded.1
        }
    }

    private func dial(report: UsageReport, petals: [Petal], ring: CGFloat) -> some View {
        let focus = hovered.flatMap { petals.indices.contains($0) ? petals[$0] : nil }
        let source = focus.map { report.groups[$0.start] ?? UsageGroup() } ?? report.all
        return VStack(spacing: 8) {
            ZStack {
                DayRingView(petals: petals, diameter: ring, hovered: $hovered) { index in
                    let hour = petals[index].start
                    if report.groups[hour] != nil { select(hour) }
                }
                BigNumberView(bytes: source.total.bytes.total,
                              caption: focus?.start.distinctHour ?? "Day total", size: ring * 0.105)
                    .frame(width: ring * 0.405)
                    .allowsHitTesting(false)
            }
            .frame(width: ring, height: ring)
            DirectionTotals(bytes: source.total.bytes)
            Group {
                if focus != nil, let top = source.leader() {
                    Text("\(top.identity.displayName) · \(FriendlyBytes.format(top.traffic.bytes.total))")
                } else { Text(" ") }
            }
            .foregroundStyle(Color.softInk)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .lineLimit(1)
        }
        .frame(width: ring)
    }

    private func leadingApp(_ top: SourceUsage, group: UsageGroup, day: Date) -> some View {
        Button { model.showDetails(top.identity, period: UsagePeriod(kind: .day, anchor: day)) } label: {
            HStack(spacing: 13) {
                AppIconView(identity: top.identity, size: 52)
                    .shadow(color: model.visuals.color(for: top.identity).opacity(0.22), radius: 9, y: 4)
                VStack(alignment: .leading, spacing: 3) {
                    Text(top.identity.kind == .app ? "Top app" : "Top service")
                        .font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(Color.lagoon)
                    Text(top.identity.displayName).font(.system(size: 19, weight: .bold, design: .rounded)).lineLimit(1)
                    if !group.unclear().isZero {
                        Text("Source unclear · \(FriendlyBytes.format(group.unclear().total))")
                            .font(.system(size: 12, design: .rounded)).foregroundStyle(Color.softInk)
                    }
                }
                Spacer(minLength: 0)
                Text(FriendlyBytes.format(top.traffic.bytes.total)).font(.system(size: 18, weight: .semibold, design: .rounded)).fixedSize()
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func open(_ moment: Moment, on day: Date) {
        if let hour = moment.hour { select(hour) }
        else if let app = moment.app, moment.kind != .away {
            model.showDetails(app.identity, period: UsagePeriod(kind: .day, anchor: day))
        } else {
            model.overviewPeriod = UsagePeriod(kind: .day, anchor: day)
            model.overviewScope = moment.kind == .away ? .background : .all
            model.mainTab = .apps
        }
    }

    private func select(_ hour: Date?) {
        hovered = nil
        withAnimation(reduced ? .easeInOut(duration: 0.14) : .spring(duration: 0.45, bounce: 0.12)) { selected = hour }
    }

    private func header(day: Date, isToday: Bool) -> some View {
        HStack(spacing: 18) {
            StepButton(symbol: "chevron.left") { step(-1) }
            Text(isToday ? "Today" : Calendar.current.isDateInYesterday(day) ? "Yesterday" :
                    day.formatted(.dateTime.weekday(.wide).month(.wide).day().year()))
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .frame(minWidth: 240)
                .contentTransition(.opacity)
            StepButton(symbol: "chevron.right") { step(1) }
                .disabled(isToday)
                .opacity(isToday ? 0.25 : 1)
        }
    }

    private func step(_ days: Int) {
        guard let next = Calendar.current.date(byAdding: .day, value: days, to: model.shownDay),
              next <= Date() || Calendar.current.isDateInToday(next) else { return }
        withAnimation(Theme.spring) { model.shownDay = next }
    }
}

/// At most three one-line cards, generated automatically and dismissible.
struct MomentsView: View {
    let moments: [Moment]
    let dismiss: (Moment) -> Void
    let open: (Moment) -> Void

    var body: some View {
        VStack(spacing: 8) {
            ForEach(moments.prefix(3)) { moment in
                MomentCard(moment: moment, dismiss: { dismiss(moment) }, open: open)
                    .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .bottom)),
                                            removal: .opacity.combined(with: .scale(scale: 0.92))))
            }
        }
        .animation(Theme.spring, value: moments.map(\.id))
    }
}

private struct MomentCard: View {
    let moment: Moment
    let dismiss: () -> Void
    let open: (Moment) -> Void
    @State private var hovering = false

    private var accent: Color {
        switch moment.kind {
        case .gap: .sunset
        case .away: .violetInk
        case .unusual: .lagoon
        default: .currentBlue
        }
    }

    private var title: String {
        switch moment.kind {
        case .gap: "Recording gap"
        case .spike: "Busiest hour"
        case .away: "While away"
        case .unusual: "Above usual"
        case .usual: "Day comparison"
        }
    }

    var body: some View {
        HStack(spacing: 2) {
            Button { open(moment) } label: {
                HStack(spacing: 11) {
                    Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                        .foregroundStyle(accent).frame(width: 34, height: 34)
                        .background(accent.opacity(0.13), in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(accent)
                        Text(moment.text.replacingOccurrences(of: "While you were away · ", with: ""))
                            .font(.system(size: 14, weight: .medium, design: .rounded))
                            .multilineTextAlignment(.leading).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    .frame(width: 22, height: 22).background(accent.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0)
            .accessibilityLabel("Dismiss \(title)")
        }
        .padding(.leading, 13).padding(.trailing, 9).padding(.vertical, 12)
        .waterSurface(18, tint: accent, highlighted: hovering)
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.18), value: hovering)
    }

    private var symbol: String {
        switch moment.kind {
        case .spike: "arrow.up.right"
        case .away: "moon.zzz"
        case .usual: "calendar"
        case .unusual: "chart.line.uptrend.xyaxis"
        case .gap: "clock.arrow.circlepath"
        }
    }
}
