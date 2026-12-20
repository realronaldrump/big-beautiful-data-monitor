import SwiftUI
import MonitorEngine
import UsageStore

/// Semantic inks for the two appearances. Text has its own colors, independent
/// of the hues extracted from app icons, which may be very pale or very dark.
extension Color {
    static func water(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }))
    }

    static let deepInk = water(0x122b53, 0xeef8ff)
    static let softInk = water(0x486282, 0xaec9e4)
    static let lagoon = water(0x006f88, 0x63eddf)
    static let currentBlue = water(0x2357ba, 0x83beff)
    static let violetInk = water(0x6644b5, 0xc7a8ff)
    static let sunset = water(0x98491a, 0xffbe87)
    static let pane = water(0xffffff, 0x17325a)
    static let lineInk = water(0x2a6e9f, 0xb4e3ff)
    static let waveCyan = water(0x00abd3, 0x33f4e8)
    static let waveBlue = water(0x2467f0, 0x4d9dff)
    static let wavePurple = water(0x8446dd, 0xac72ff)
}

struct WaterBackdrop: View {
    var quiet = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        ZStack {
            LinearGradient(colors: [.water(0xe2f4ff, 0x0a1c39), .water(0xf3f8ff, 0x091630), .water(0xe9e8ff, 0x161838)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if !opaque {
                GeometryReader { area in
                    let w = area.size.width
                    let h = area.size.height
                    RadialGradient(colors: [Color.waveCyan.opacity(scheme == .dark ? 0.17 : 0.21), .clear],
                                   center: UnitPoint(x: 0, y: 0.35), startRadius: 0, endRadius: w * 0.62)
                    RadialGradient(colors: [Color.wavePurple.opacity(0.19), .clear],
                                   center: UnitPoint(x: 1, y: 0.86), startRadius: 0, endRadius: max(w, h) * 0.61)
                    RadialGradient(colors: [Color.waveBlue.opacity(0.12), .clear],
                                   center: UnitPoint(x: 0.67, y: 0), startRadius: 0, endRadius: w * 0.52)
                    WaterLines()
                        .opacity(quiet ? 0.32 : 0.82)
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Two fans of cubic curves twist through a common fold like the glass wave
/// on the app icon. The background is completely static between resizes.
private struct WaterLines: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let colors = Gradient(colors: [.waveCyan, .waveBlue, .wavePurple])
            let tint = GraphicsContext.Shading.linearGradient(colors, startPoint: .zero, endPoint: CGPoint(x: w, y: 0))
            for band in 0..<2 {
                for i in 0...32 {
                    let t = CGFloat(i) / 32
                    var path = Path()
                    if band == 0 {
                        path.move(to: CGPoint(x: -0.01 * w, y: h * (0.66 + 0.29 * t)))
                        path.addCurve(to: CGPoint(x: w * 1.01, y: h * (0.77 + 0.18 * t)),
                                      control1: CGPoint(x: 0.32 * w, y: h * (1.26 - 0.52 * t)),
                                      control2: CGPoint(x: 0.66 * w, y: h * (0.66 + 0.67 * t)))
                    } else {
                        path.move(to: CGPoint(x: -0.01 * w, y: h * (0.89 + 0.14 * t)))
                        path.addCurve(to: CGPoint(x: 1.02 * w, y: h * (0.6 + 0.35 * t)),
                                      control1: CGPoint(x: 0.42 * w, y: h * (0.66 + 0.5 * t)),
                                      control2: CGPoint(x: 0.59 * w, y: h * (1.42 - 0.58 * t)))
                    }
                    context.opacity = (band == 0 ? 0.31 : 0.19) * (1 - t * 0.85)
                    context.stroke(path, with: tint, lineWidth: i == 0 ? 1.4 : 0.7)
                }
            }
        }
    }
}

struct WaveMark: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let spectrum = Gradient(colors: [.waveCyan, .waveBlue, .wavePurple])
            let color = GraphicsContext.Shading.linearGradient(spectrum, startPoint: .zero, endPoint: CGPoint(x: w, y: h))
            for i in 0...12 {
                let t = CGFloat(i) / 12
                var path = Path()
                path.move(to: CGPoint(x: 0.04*w, y: (0.58 + t*0.1)*h))
                path.addCurve(to: CGPoint(x: 0.96*w, y: (0.32 + t*0.13)*h),
                              control1: CGPoint(x: 0.36*w, y: (-0.42 + t*0.9)*h),
                              control2: CGPoint(x: 0.6*w, y: (1.46 - t*0.82)*h))
                context.opacity = 0.98 - 0.4*t
                context.stroke(path, with: color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
        }
        .frame(width: 37, height: 27)
        .shadow(color: .waveBlue.opacity(0.25), radius: 6, y: 2)
        .accessibilityHidden(true)
    }
}

private struct WaterSurface: ViewModifier {
    let radius: CGFloat
    let tint: Color
    let highlighted: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let fill = Color.pane.opacity(opaque ? 1 : (scheme == .dark ? 0.5 : 0.65))
        content
            .background {
                shape.fill(fill)
                    .overlay(shape.fill(LinearGradient(colors: [tint.opacity(highlighted ? 0.2 : 0.07), .clear],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing)))
                    .overlay(shape.strokeBorder(LinearGradient(colors: [Color.lineInk.opacity(0.23), tint.opacity(highlighted ? 0.68 : 0.09)],
                                                             startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
                    .shadow(color: .water(0x325b97,0x040917).opacity(highlighted ? 0.14 : 0.06), radius: 11, y: 6)
            }
    }
}

extension View {
    func waterSurface(_ radius: CGFloat = 20, tint: Color = .waveBlue, highlighted: Bool = false) -> some View {
        modifier(WaterSurface(radius: radius, tint: tint, highlighted: highlighted))
    }
}

struct WaterButton: ButtonStyle {
    var prominent = false
    var compact = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .padding(.horizontal, compact ? 0 : 16)
            .frame(height: compact ? 32 : 35)
            .foregroundStyle(prominent ? Color(red: 0.02, green: 0.14, blue: 0.25) : .deepInk)
            .background {
                if prominent {
                    Capsule().fill(LinearGradient(colors: [.init(red: 0.43, green: 0.96, blue: 0.88),
                                                           .init(red: 0.44, green: 0.77, blue: 1)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .shadow(color: .waveCyan.opacity(0.2), radius: 9, y: 4)
                } else { Capsule().fill(Color.pane.opacity(0.62)) }
            }
            .overlay(Capsule().strokeBorder(Color.lineInk.opacity(0.17)))
            .contentShape(Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.74 : 1) : 0.37)
            .scaleEffect(configuration.isPressed && !reduced ? 0.96 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
    }
}

struct WaveSwitch<Key: Hashable>: View {
    struct Item: Identifiable {
        let id: Key
        let name: String
        let symbol: String
        var value: String? = nil
    }
    @Binding var selection: Key
    let items: [Item]
    var small = false
    @State private var hover: Key?
    @Namespace private var movement
    @Environment(\.accessibilityReduceMotion) private var reduced
    var body: some View {
        HStack(spacing: 3) {
            ForEach(items) { item in
                let active = selection == item.id
                Button {
                    withAnimation(reduced ? .easeInOut(duration: 0.15) : .spring(duration: 0.4, bounce: 0.17)) {
                        selection = item.id
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.symbol)
                            .font(.system(size: small ? 12 : 14, weight: .medium))
                            .foregroundStyle(active ? Color.water(0x07508b,0x081e42) : Color.currentBlue)
                        Text(item.name)
                        if let value = item.value { Text(value).monospacedDigit().opacity(0.84) }
                    }
                    .lineLimit(1)
                    .font(.system(size: small ? 12 : 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(active ? Color(red: 0.035, green: 0.14, blue: 0.26) : .softInk)
                    .padding(.horizontal, small ? 12 : 15)
                    .frame(height: small ? 32 : 37)
                    .contentShape(Capsule())
                    .background {
                        if active {
                            Capsule().fill(LinearGradient(colors: [.init(red: 0.51, green: 0.98, blue: 0.91),
                                                                   .init(red: 0.51, green: 0.81, blue: 1)],
                                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                                .overlay(Capsule().strokeBorder(.white.opacity(0.34)))
                                .shadow(color: .waveCyan.opacity(0.23), radius: 8, y: 2)
                                .matchedGeometryEffect(id: "selection", in: movement)
                        } else if hover == item.id {
                            Capsule().fill(Color.waveBlue.opacity(0.13))
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .onHover { inside in hover = inside ? item.id : (hover == item.id ? nil : hover) }
            }
        }
        .padding(4)
        .waterSurface(30)
        .fixedSize()
        .animation(reduced ? nil : .spring(duration: 0.35), value: selection)
    }
}

struct LiveSpeed: View {
    let rate: ByteCounts
    var large = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: large ? 20 : 12) {
                reading(rate.down, download: true)
                Rectangle().fill(Color.lineInk.opacity(0.22)).frame(width: 1, height: large ? 34 : 28)
                reading(rate.up, download: false)
            }
            .fixedSize()
            VStack(alignment: .trailing, spacing: 3) {
                reading(rate.down, download: true, compact: true)
                reading(rate.up, download: false, compact: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Live network speeds")
        .accessibilityValue("Download \(FriendlyBytes.rate(rate.down)), upload \(FriendlyBytes.rate(rate.up))")
    }

    private func reading(_ bytes: UInt64, download: Bool, compact: Bool = false) -> some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 2))
        return layout {
            HStack(spacing: 3) {
                Image(systemName: download ? "arrow.down" : "arrow.up").fontWeight(.bold)
                if !compact { Text(download ? "Download" : "Upload") }
            }
            .font(.system(size: large ? 13 : 11, weight: .semibold, design: .rounded))
            .foregroundStyle(download ? Color.lagoon : Color.violetInk)
            Text(FriendlyBytes.rate(bytes))
                .font(.system(size: large ? 21 : (compact ? 13 : 15), weight: .semibold, design: .rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
                .frame(width: large ? 115 : (compact ? 72 : 78), alignment: compact ? .trailing : .center)
                .contentTransition(reduced ? .identity : .numericText(value: Double(bytes)))
                .animation(reduced ? nil : .easeOut(duration: 0.18), value: bytes)
        }
    }
}
