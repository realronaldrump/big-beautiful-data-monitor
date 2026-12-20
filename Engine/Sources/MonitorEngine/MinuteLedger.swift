import Foundation

/// The time at which a delta was observed need not be the time of the transfer.
public struct RecordingGap: Sendable, Codable, Equatable {
    public let previous: Date
    public let observed: Date
    public let bytes: ByteCounts
    /// For old data the first minute after a break is known, but its actual gap delta is not.
    public let inferred: Bool

    public init(previous: Date, observed: Date, bytes: ByteCounts, inferred: Bool = false) {
        self.previous = previous
        self.observed = observed
        self.bytes = bytes
        self.inferred = inferred
    }
}

public struct MinuteSummary: Sendable, Codable {
    public let minute: Date
    public let total: ByteCounts
    public let apps: [AppIdentity: ByteCounts]
    public let network: NetworkKind
    public let idle: Bool
    public let gap: RecordingGap?
    /// Raw nettop counts for unresolved rows. Optional for older retry journals.
    public let unrecognized: [String: ByteCounts]?

    public init(minute: Date, total: ByteCounts, apps: [AppIdentity: ByteCounts], network: NetworkKind, idle: Bool,
                gap: RecordingGap? = nil, unrecognized: [String: ByteCounts]? = nil) {
        self.minute = minute
        self.total = total
        self.apps = apps
        self.network = network
        self.idle = idle
        self.gap = gap
        self.unrecognized = unrecognized
    }
}

/// One bucket per network and minute. App deltas can arrive up to one sampling
/// interval late, so retain the interface observations they cover until closing.
public struct MinuteLedger: Sendable {
    private struct Key: Hashable {
        let minute: Date
        let network: NetworkKind
    }
    private struct Bucket {
        var total = ByteCounts.zero
        var packets = PacketCounts.zero
        var apps: [AppIdentity: ByteCounts] = [:]
        var relays: [AppIdentity: ByteCounts] = [:]
        var unrecognized: [String: ByteCounts] = [:]
    }
    private struct Reading {
        let time: Date
        let key: Key
        let bytes: ByteCounts
    }
    private var readings: [Reading] = []
    private var buckets: [Key: Bucket] = [:]
    private var idle: [Date: Bool] = [:]
    public var grace: TimeInterval

    public init(grace: TimeInterval = 15) { self.grace = grace }

    public static func minuteStart(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
    }

    public mutating func add(_ tick: UsageTick) -> [MinuteSummary] {
        if let previous = tick.gapStart {
            var ready = close()
            let gap = RecordingGap(previous: previous, observed: tick.time, bytes: tick.total)
            ready.append(MinuteSummary(minute: Self.minuteStart(tick.time), total: tick.total,
                                        apps: tick.total.isZero ? [:] : [.gap: tick.total],
                                        network: .other, idle: false, gap: gap))
            return ready
        }

        let midpoint = tick.time.addingTimeInterval(-0.5)
        let minute = Self.minuteStart(midpoint)
        let key = Key(minute: minute, network: tick.network)
        buckets[key, default: Bucket()].total += tick.total
        buckets[key, default: Bucket()].packets += tick.packets
        idle[minute] = tick.secondsSinceInput >= IdleClock.idleThreshold
        readings.append(Reading(time: midpoint, key: key, bytes: tick.total))

        if !tick.apps.isEmpty || !tick.relays.isEmpty {
            // Weight a sample spanning a switch by what actually moved in each
            // direction on either side. Use the tick's own bucket for instantaneous samples.
            var weights: [Key: ByteCounts] = [:]
            if let span = tick.appSpan, span.duration > 0 {
                for reading in readings where reading.time >= span.start.addingTimeInterval(-0.5) && reading.time < span.end {
                    weights[reading.key, default: .zero] += reading.bytes
                }
            }
            if weights.isEmpty { weights[key] = tick.total }
            let sum = weights.values.reduce(.zero, +)
            for (part, value) in weights {
                func fraction(_ bytes: ByteCounts) -> ByteCounts {
                    guard weights.count > 1 else { return bytes }
                    func share(_ amount: UInt64, _ weight: UInt64, _ total: UInt64) -> UInt64 {
                        total == 0 ? 0 : UInt64((Double(amount) * Double(weight) / Double(total)).rounded())
                    }
                    return ByteCounts(down: share(bytes.down, value.down, sum.down), up: share(bytes.up, value.up, sum.up))
                }
                for (app, bytes) in tick.apps { buckets[part, default: Bucket()].apps[app, default: .zero] += fraction(bytes) }
                for (app, bytes) in tick.relays { buckets[part, default: Bucket()].relays[app, default: .zero] += fraction(bytes) }
                for (name, bytes) in tick.unrecognized {
                    buckets[part, default: Bucket()].unrecognized[name, default: .zero] += fraction(bytes)
                }
            }
        }
        return close(before: tick.time.addingTimeInterval(-grace))
    }

    /// Preview the very same reconciliation used by persisted history.
    public var openMinutes: [MinuteSummary] { buckets.keys.map(summary) }

    public var unsaved: (total: ByteCounts, apps: [AppIdentity: ByteCounts]) {
        openMinutes.totals
    }

    public mutating func close(before cutoff: Date = .distantFuture) -> [MinuteSummary] {
        let ready = buckets.keys.filter { $0.minute.addingTimeInterval(60) <= cutoff }.sorted {
            $0.minute == $1.minute ? $0.network.rawValue < $1.network.rawValue : $0.minute < $1.minute
        }
        guard !ready.isEmpty else { return [] }
        let result = ready.map(summary)
        for key in ready {
            buckets[key] = nil
            idle[key.minute] = nil
        }
        readings.removeAll { $0.key.minute.addingTimeInterval(60) <= cutoff }
        return result
    }

    private func summary(_ key: Key) -> MinuteSummary {
        let bucket = buckets[key]!
        var identities: [String: AppIdentity] = [:]
        for app in bucket.apps.keys { identities[app.key] = app }
        for relay in bucket.relays.keys where identities[relay.key] == nil { identities[relay.key] = relay }
        let result = Reconciler.reconcile(
            total: bucket.total, packets: bucket.packets,
            apps: Dictionary(bucket.apps.map { ($0.key.key, $0.value) }, uniquingKeysWith: +),
            relays: Dictionary(bucket.relays.map { ($0.key.key, $0.value) }, uniquingKeysWith: +)
        )
        var apps: [AppIdentity: ByteCounts] = [:]
        for (id, bytes) in result.apps { apps[identities[id]!, default: .zero] += bytes }
        if !result.unexplained.isZero { apps[.unmatched, default: .zero] += result.unexplained }
        return MinuteSummary(minute: key.minute, total: bucket.total, apps: apps, network: key.network,
                             idle: idle[key.minute] ?? false,
                             unrecognized: apps[.unresolved] == nil ? nil : bucket.unrecognized)
    }
}

public extension Array where Element == MinuteSummary {
    var totals: (total: ByteCounts, apps: [AppIdentity: ByteCounts]) {
        var total = ByteCounts.zero
        var apps: [AppIdentity: ByteCounts] = [:]
        for minute in self {
            total += minute.total
            for (app, bytes) in minute.apps { apps[app, default: .zero] += bytes }
        }
        return (total, apps)
    }
}
