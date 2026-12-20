import Foundation

/// One second of the live buffer.
public struct LiveSample: Sendable {
    public let time: Date
    public let total: ByteCounts
    public let apps: [AppIdentity: ByteCounts]
    public let duration: TimeInterval
    public var rate: ByteCounts { total.perSecond(over: duration) }
}

/// The last 15 minutes at one-second resolution, in memory only.
/// Feeds the popover's live ribbon and the Now view.
public struct LiveBuffer: Sendable {
    public static let duration: TimeInterval = 15 * 60

    private var samples: [LiveSample] = []
    private var start = 0

    public init() {}

    public mutating func append(_ tick: UsageTick) {
        if tick.gapStart != nil {
            // An interval without readings has no instantaneous rate.
            self = LiveBuffer()
            return
        }
        guard tick.duration > 0, tick.duration.isFinite else { return }
        samples.append(LiveSample(time: tick.time, total: tick.total, apps: tick.apps, duration: tick.duration))
        // Drop expired samples in batches rather than shifting the array every second.
        let cutoff = tick.time.addingTimeInterval(-Self.duration)
        while start < samples.count, samples[start].time <= cutoff { start += 1 }
        if start > 120 {
            samples.removeFirst(start)
            start = 0
        }
    }

    /// Samples from the last `seconds`, oldest first.
    public func recent(_ seconds: TimeInterval, now: Date = Date()) -> ArraySlice<LiveSample> {
        let cutoff = now.addingTimeInterval(-seconds)
        let first = samples[start...].firstIndex { $0.time > cutoff } ?? samples.endIndex
        return samples[first...]
    }

    /// Smooth the most recent readings over their actual duration. Always use
    /// the interface counters, including when per-app sampling is slower or offline.
    public func currentRate(now: Date = Date()) -> ByteCounts {
        let cutoff = now.addingTimeInterval(-2.5)
        var total = ByteCounts.zero
        var elapsed: TimeInterval = 0
        for sample in samples[start...].reversed() {
            guard sample.time > cutoff else { break }
            total += sample.total
            elapsed += sample.duration
        }
        return total.perSecond(over: elapsed)
    }

    /// Each app's bytes over the last `seconds`, busiest first.
    public func apps(over seconds: TimeInterval, now: Date = Date()) -> [(app: AppIdentity, bytes: ByteCounts)] {
        var totals: [AppIdentity: ByteCounts] = [:]
        for sample in recent(seconds, now: now) {
            for (app, bytes) in sample.apps { totals[app, default: .zero] += bytes }
        }
        return totals.map { ($0.key, $0.value) }.sorted { $0.bytes.total > $1.bytes.total }
    }

    public var isEmpty: Bool { start == samples.count }
}
