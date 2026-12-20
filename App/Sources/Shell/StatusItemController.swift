import AppKit
import MonitorEngine

/// The menu bar item: a small monochrome wave that rises and falls with live activity,
/// redrawn once a second (no animation loop), with the live speed beside it if wanted.
@MainActor
final class StatusItemController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let model: MonitorModel
    private let onClick: (NSStatusBarButton) -> Void

    init(model: MonitorModel, onClick: @escaping (NSStatusBarButton) -> Void) {
        self.model = model
        self.onClick = onClick
        super.init()
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("Big Beautiful Data Monitor")
            button.toolTip = nil
        }
        refresh()
    }

    var button: NSStatusBarButton? { item.button }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        onClick(sender)
    }

    private var shownStep = -1
    private var shownAttention = false
    private var shownRates: MenuBarRates?

    /// Called every second; touches the menu bar only when something visibly changed,
    /// so a quiet Mac costs next to nothing.
    func refresh() {
        guard let button = item.button else { return }
        // Redraw only for a real change: a little hysteresis keeps faint background traffic
        // from nudging the wave (and waking the menu bar) every second.
        let reading = model.menuReading
        let raw = reading.level * Double(MenuBarWave.steps)
        let step = abs(raw - Double(shownStep)) >= 0.75 ? Int(raw.rounded()) : shownStep
        let warning = model.warning
        let attention = warning != nil
        let rates = MenuBarRates(reading.rate)
        let visible = model.showSpeedInMenuBar ? rates : nil
        if step != shownStep || attention != shownAttention || visible != shownRates {
            let wave = MenuBarWave.image(level: Double(step) / Double(MenuBarWave.steps), attention: attention)
            button.image = visible?.image(with: wave) ?? wave
            shownStep = step
            shownAttention = attention
            shownRates = visible
        }
        let description = [warning, rates.description].compactMap { $0 }.joined(separator: "\n")
        if button.toolTip != description {
            button.toolTip = description
            button.setAccessibilityValue(description)
        }
    }
}

/// One template image keeps both lines aligned in the same compact slot
/// and lets macOS apply the right contrast on any menu bar background.
struct MenuBarRates: Equatable {
    let down: String
    let up: String

    init(_ rate: ByteCounts) {
        down = FriendlyBytes.rate(rate.down)
        up = FriendlyBytes.rate(rate.up)
    }

    var description: String { "Download \(down), upload \(up)" }

    func image(with wave: NSImage) -> NSImage {
        let size = NSSize(width: wave.size.width + 70, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            wave.draw(at: NSPoint(x: 0, y: 3), from: .zero, operation: .sourceOver, fraction: 1)
            let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
            let style = NSMutableParagraphStyle()
            style.alignment = .right
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black,
                                                            .paragraphStyle: style]
            for (label, y, direction) in [(down, CGFloat(16.5), CGFloat(-1)), (up, 5.5, 1)] {
                let x = wave.size.width + 7
                let tip = y + direction * 3.5
                let arrow = NSBezierPath()
                arrow.move(to: NSPoint(x: x, y: y - direction * 3.5))
                arrow.line(to: NSPoint(x: x, y: tip))
                arrow.move(to: NSPoint(x: x - 2.5, y: tip - direction * 2.5))
                arrow.line(to: NSPoint(x: x, y: tip))
                arrow.line(to: NSPoint(x: x + 2.5, y: tip - direction * 2.5))
                arrow.lineWidth = 1.25
                arrow.lineCapStyle = .round
                arrow.lineJoinStyle = .round
                NSColor.black.setStroke()
                arrow.stroke()
                (label as NSString).draw(in: NSRect(x: x + 5, y: y - 6, width: rect.maxX - x - 5, height: 12),
                                         withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Draws the menu bar wave as a template image, so it matches the menu bar in light and dark.
enum MenuBarWave {
    static let size = NSSize(width: 22, height: 16)
    /// Levels are drawn in 12 steps: finer changes would not be visible at menu bar size.
    static let steps = 12

    /// `level` is 0 (idle: a calm, nearly flat wave) to 1 (very busy). `attention` adds a small dot,
    /// shown only when per-app numbers are unavailable after a macOS update.
    static func image(level: Double, attention: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath()
            let midY = rect.midY
            let inset: CGFloat = 2
            let width = rect.width - inset * 2
            let amplitude = 1.3 + CGFloat(level) * 5.2
            let steps = 44
            for step in 0...steps {
                let t = CGFloat(step) / CGFloat(steps)
                // Two soft crests, tapering at both ends so it reads as a wave, not a line.
                let envelope = sin(t * .pi)
                let y = midY + amplitude * envelope * sin(t * .pi * 3 - .pi / 2 + 0.6)
                let point = NSPoint(x: inset + t * width, y: y)
                step == 0 ? path.move(to: point) : path.line(to: point)
            }
            path.lineWidth = 1.7
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.black.setStroke()
            path.stroke()
            if attention {
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 4, y: rect.maxY - 4, width: 3.5, height: 3.5)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
