import SwiftUI
import MonitorEngine
import UsageStore

/// One hour of the ring.
struct Petal: Identifiable, Equatable {
    let hour: Int
    let start: Date
    var down: Double
    var up: Double
    var color: Color {
        didSet { upColor = color.uploadShade() }
    }
    /// The lighter shade for uploads, worked out once rather than on every frame.
    private(set) var upColor: Color
    var isFuture: Bool
    var isCurrent: Bool
    var id: Int { hour }
    var total: Double { down + up }

    init(hour: Int, start: Date, down: Double, up: Double, color: Color, isFuture: Bool, isCurrent: Bool) {
        self.hour = hour
        self.start = start
        self.down = down
        self.up = up
        self.color = color
        self.upColor = color.uploadShade()
        self.isFuture = isFuture
        self.isCurrent = isCurrent
    }
}

/// A 24-hour ring like a clock face, midnight at the top. Each hour is a petal whose length is
/// that hour's usage: downloads reach outward, uploads reach inward in a lighter shade.
struct DayRingView: View {
    let petals: [Petal]
    let diameter: CGFloat
    var interactive = true
    @Binding var hovered: Int?
    var selected: Int?
    var select: (Int) -> Void = { _ in }
    private var step: Double { 360 / Double(max(petals.count, 1)) }
    private var baseRadius: CGFloat { diameter * 0.315 }
    private var outward: CGFloat { diameter * 0.145 }
    private var inward: CGFloat { baseRadius * 0.30 }
    private var petalWidth: CGFloat { 2 * .pi * baseRadius / CGFloat(max(petals.count, 1)) * 0.56 }

    var body: some View {
        let peak = max(1, petals.map { max($0.down, $0.up) }.max() ?? 1)
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [.pane.opacity(0.48), .waveBlue.opacity(0.04), .waveCyan.opacity(0.10), .clear],
                                     center: .center, startRadius: 0, endRadius: diameter * 0.495))
            Circle()
                .strokeBorder(AngularGradient(colors: [.waveCyan, .waveBlue, .wavePurple, .waveCyan], center: .center)
                    .opacity(0.43), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [0.1, 5]))
                .frame(width: baseRadius * 2, height: baseRadius * 2)
            Circle()
                .strokeBorder(Color.lineInk.opacity(0.13), lineWidth: 1)
                .frame(width: diameter * 0.445, height: diameter * 0.445)
            // Ticks frame the clock. Their positions follow the actual local day.
            DialTicks(count: petals.count).stroke(Color.currentBlue.opacity(0.26), lineWidth: 1)
            ForEach(petals.filter { Calendar.current.component(.hour, from: $0.start).isMultiple(of: 6) }) { petal in
                let hour = petal.hour
                Circle()
                    .fill(Color.lagoon.opacity(hour == 0 ? 1 : 0.7))
                    .frame(width: hour == 0 ? 4 : 3, height: hour == 0 ? 4 : 3)
                    .offset(y: -diameter * 0.48)
                    .rotationEffect(.degrees(Double(hour) * step))
            }
            ForEach(petals) { petal in
                petalView(petal, peak: peak)
                    .breathing(fade: 0.24, enabled: petal.isCurrent)
            }
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
        .onContinuousHover { phase in
            guard interactive else { return }
            switch phase {
            case .active(let location): hovered = hour(at: location)
            case .ended: hovered = nil
            }
        }
        .gesture(SpatialTapGesture().onEnded { value in
            guard interactive else { return }
            if let hour = hour(at: value.location) { select(hour) }
        })
        .animation(Theme.softSpring, value: petals.map { [$0.down, $0.up] })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Usage by hour")
    }

    @ViewBuilder
    private func petalView(_ petal: Petal, peak: Double) -> some View {
        let angle = Angle.degrees((Double(petal.hour) + 0.5) * step)
        let dimmed = (hovered ?? selected).map { $0 != petal.hour } ?? false
        let opacity = petal.isFuture ? 0.12 : (dimmed ? 0.4 : 1)
        if petal.total <= 0 {
            Circle()
                .fill(Color.currentBlue.opacity(petal.isFuture ? 0.35 : 0.5))
                .frame(width: petalWidth * 0.32, height: petalWidth * 0.32)
                .offset(y: -baseRadius)
                .rotationEffect(angle)
                .opacity(opacity)
        } else {
            // One petal per hour, crossing the ring's line: downloads reach outward, uploads inward
            // in a lighter shade of the same hue (only when there is enough to see).
            let outLength = petal.down > 0 ? max(petalWidth, outward * CGFloat((petal.down / peak).squareRoot())) : 0
            let showsUp = petal.up / peak > 0.02
            let inLength = showsUp ? min(inward, outward * CGFloat((petal.up / peak).squareRoot())) : 0
            let length = max(petalWidth, outLength + inLength)
            let split = length > 0 ? outLength / length : 1
            Capsule()
                .fill(LinearGradient(stops: [
                    .init(color: petal.color, location: 0),
                    .init(color: petal.color.opacity(0.82), location: max(0, split - 0.001)),
                    .init(color: petal.upColor, location: split),
                    .init(color: petal.upColor.opacity(0.85), location: 1),
                ], startPoint: .top, endPoint: .bottom))
                .frame(width: petalWidth, height: length)
                .offset(y: -(baseRadius - inLength + length / 2))
            .rotationEffect(angle)
            .opacity(opacity)
            .shadow(color: petal.color.opacity((hovered ?? selected) == petal.hour ? 0.62 : 0.24), radius: 7)
            .scaleEffect((hovered ?? selected) == petal.hour ? 1.045 : 1)
            .animation(.snappy(duration: 0.25), value: hovered)
        }
    }

    private func hour(at location: CGPoint) -> Int? {
        let dx = location.x - diameter / 2
        let dy = location.y - diameter / 2
        let distance = sqrt(dx * dx + dy * dy)
        guard distance > baseRadius * 0.55, distance < baseRadius + outward + 26 else { return nil }
        var degrees = atan2(dx, -dy) * 180 / .pi
        if degrees < 0 { degrees += 360 }
        let hour = Int(degrees / step) % max(1, petals.count)
        return petals.contains { $0.hour == hour && !$0.isFuture } ? hour : nil
    }
}

private struct DialTicks: Shape {
    let count: Int
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for i in 0..<(count * 5) {
            let a = CGFloat(i) / CGFloat(count * 5) * 2 * .pi
            func point(_ r: CGFloat) -> CGPoint {
                CGPoint(x: rect.midX + sin(a) * rect.width * r, y: rect.midY - cos(a) * rect.width * r)
            }
            path.move(to: point(i % 5 == 0 ? 0.438 : 0.45))
            path.addLine(to: point(0.458))
        }
        return path
    }
}

extension UsageReport {
    @MainActor
    func petals(model: MonitorModel, scope: UsageScope = .all) -> [Petal] {
        let calendar = Calendar.current
        let now = Date()
        let current = calendar.dateInterval(of: .hour, for: now)?.start
        return calendar.usageHours(in: interval).enumerated().map { index, date in
            let group = groups[date]
            let bytes = group?.total[scope] ?? .zero
            let color = group?.ranked(scope).first.map { model.visuals.color(for: $0.identity) }
                ?? model.visuals.color(forKey: nil, in: [:])
            return Petal(hour: index, start: date, down: Double(bytes.down), up: Double(bytes.up),
                         color: color, isFuture: date > now, isCurrent: date == current)
        }
    }
}
