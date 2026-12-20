import Foundation

/// Bytes moved in each direction. "Down" is received, "up" is sent.
public struct ByteCounts: Sendable, Hashable, Codable {
    public var down: UInt64
    public var up: UInt64

    public static let zero = ByteCounts(down: 0, up: 0)

    public init(down: UInt64, up: UInt64) {
        self.down = down
        self.up = up
    }

    public var total: UInt64 { down &+ up }
    public var isZero: Bool { down == 0 && up == 0 }

    public static func + (lhs: ByteCounts, rhs: ByteCounts) -> ByteCounts {
        ByteCounts(down: lhs.down &+ rhs.down, up: lhs.up &+ rhs.up)
    }

    public static func += (lhs: inout ByteCounts, rhs: ByteCounts) {
        lhs = lhs + rhs
    }

    func perSecond(over elapsed: TimeInterval) -> ByteCounts {
        guard elapsed.isFinite, elapsed > 0 else { return .zero }
        func rate(_ amount: UInt64) -> UInt64 {
            let value = (Double(amount) / elapsed).rounded()
            return value < Double(UInt64.max) ? UInt64(value) : .max
        }
        return ByteCounts(down: rate(down), up: rate(up))
    }
}

/// Friendly units: KB, MB or GB (decimal, like Finder) with at most one decimal.
public enum FriendlyBytes {
    public static func format(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        let (scaled, unit): (Double, String) =
            value >= 1e9 ? (value / 1e9, "GB") :
            value >= 1e6 ? (value / 1e6, "MB") :
            (value / 1e3, "KB")
        if bytes > 0 && scaled < 0.1 { return "0.1 \(unit)" }
        // One decimal only while it adds meaning (under 10), and never a trailing ".0".
        let rounded = scaled < 10 ? (scaled * 10).rounded() / 10 : scaled.rounded()
        if rounded == rounded.rounded() { return "\(Int(rounded)) \(unit)" }
        return String(format: "%.1f %@", rounded, unit)
    }

    /// Extra precision in the inspector, where the individual amounts matter.
    public static func detail(_ bytes: UInt64) -> String {
        if bytes == 0 { return "0 KB" }
        if bytes < 1_000 { return "<1 KB" }
        let unit: (Double, String) = bytes >= 1_000_000_000 ? (1e9, "GB")
            : bytes >= 1_000_000 ? (1e6, "MB") : (1e3, "KB")
        let value = (Double(bytes) / unit.0).formatted(.number.precision(.fractionLength(0...2)))
        return "\(value) \(unit.1)"
    }

    public static func rate(_ bytesPerSecond: UInt64) -> String {
        // Avoid briefly displaying "1000 KB/s" in a fixed-width menu bar slot.
        switch bytesPerSecond {
        case 999_500..<1_000_000: "1 MB/s"
        case 999_500_000..<1_000_000_000: "1 GB/s"
        default: format(bytesPerSecond) + "/s"
        }
    }
}
