import Foundation

/// One second of live activity.
public struct UsageTick: Sendable {
    public let time: Date
    /// The true total for this second, from the interface counters.
    public let total: ByteCounts
    /// Packets on the physical interfaces this second, used to estimate header bytes.
    public let packets: PacketCounts
    /// Per-app bytes from any `nettop` sample that arrived during this second, before reconciling.
    public let apps: [AppIdentity: ByteCounts]
    /// Bytes seen in relays (proxies and VPN tunnels), which mostly repeat other apps' bytes.
    /// Kept apart: they only count toward what the apps cannot explain.
    public let relays: [AppIdentity: ByteCounts]
    /// The stretch of time those app bytes cover (one sampling interval). Nil when no sample arrived.
    public let appSpan: DateInterval?
    public let network: NetworkKind
    public let secondsSinceInput: TimeInterval
    /// Non-nil for a counter delta across sleep or suspended sampling.
    public var gapStart: Date? = nil
    /// Actual elapsed time between interface readings. Timer delivery can vary.
    public var duration: TimeInterval = 1
    /// Subset of apps[.unresolved], for local diagnosis only. Never add to totals.
    var unrecognized: [String: ByteCounts] = [:]
}

/// Ties the sources together and emits a `UsageTick` every second on its own queue:
/// interface counters for the true total, `nettop` for the per-app split, attribution,
/// network kind and idle time. All work happens off the main thread.
public final class UsageEngine: @unchecked Sendable {
    public var onTick: (@Sendable (UsageTick) -> Void)?
    public var onPerAppStatus: (@Sendable (NettopSampler.Status) -> Void)?
    /// Debug detail: every resolved `nettop` row, for the probe.
    public var onResolvedRows: (@Sendable ([(row: NettopRow, resolution: ProcessResolver.Resolution)]) -> Void)?

    public let resolver: ProcessResolver
    private let queue = DispatchQueue(label: "usage.engine", qos: .utility)
    private let sampler: NettopSampler
    private let network = NetworkKindMonitor()
    private var meter = InterfaceMeter()
    private var idle = IdleClock.Cached()
    private var timer: DispatchSourceTimer?
    private var pendingApps: [AppIdentity: ByteCounts] = [:]
    private var pendingRelays: [AppIdentity: ByteCounts] = [:]
    private var pendingUnrecognized: [String: ByteCounts] = [:]
    private var pendingSpan: DateInterval?
    private var lastSampleTime: Date?
    private var lastReading: Date?
    private var sampleBaseline: Date?

    public init(perAppInterval: Int = 1, resolver: ProcessResolver = ProcessResolver()) {
        self.resolver = resolver
        sampler = NettopSampler(interval: perAppInterval, queue: queue)
        sampler.onBaseline = { [weak self] sample in
            for row in sample.rows { _ = self?.resolver.resolve(pid: row.pid, nettopName: row.name) }
        }
        sampler.onSample = { [weak self] sample, time in self?.receive(sample, at: time) }
        sampler.onStatus = { [weak self] status in
            guard let self else { return }
            if status != .running { lastSampleTime = nil }
            else { sampleBaseline = Date() }
            onPerAppStatus?(status)
        }
    }

    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            // Take a separate reading before per-app sampling resumes. Counter changes
            // across this interval are never a live speed or assigned to the new network.
            if lastReading != nil {
                tick(resuming: true)
            } else {
                _ = meter.sample()
                lastReading = Date()
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            // Generous leeway lets macOS batch this wakeup with others.
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
        sampler.start()
    }

    /// Stops sampling and waits until no more ticks can arrive. Do not call from `onTick`.
    public func stop() {
        sampler.stop()
        queue.sync { [self] in
            if timer != nil { tick() }
            timer?.cancel()
            timer = nil
            lastSampleTime = nil
            pendingApps = [:]
            pendingRelays = [:]
            pendingUnrecognized = [:]
            pendingSpan = nil
        }
    }

    /// Only when deliberately erasing history. Normal sleep retains the meter.
    public func resetBaseline() {
        queue.sync {
            meter = InterfaceMeter()
            lastReading = nil
            idle = IdleClock.Cached()
        }
    }

    /// 1 s while something is on screen, 10 s otherwise (see the performance budget).
    public func setPerAppInterval(_ seconds: Int) {
        sampler.setInterval(seconds)
    }

    private func receive(_ sample: NettopSample, at time: Date) {
        // The first delta after a (re)start covers roughly one interval.
        let start = max(lastSampleTime ?? sampleBaseline ?? time, time.addingTimeInterval(-Double(sampler.interval * 2)))
        lastSampleTime = time
        var resolved: [(row: NettopRow, resolution: ProcessResolver.Resolution)] = []
        for row in sample.rows {
            // A process can be idle now and gone by the time nettop reports
            // its final bytes. Keep its verified owner even for zero rows.
            let resolution = resolver.resolve(pid: row.pid, nettopName: row.name)
            guard !row.bytes.isZero else { continue }
            if resolution.isRelay {
                pendingRelays[resolution.identity, default: .zero] += row.bytes
            } else {
                pendingApps[resolution.identity, default: .zero] += row.bytes
                if resolution.method == .unknown, let name = Self.diagnosticName(row.name) {
                    pendingUnrecognized[name, default: .zero] += row.bytes
                }
            }
            resolved.append((row, resolution))
        }
        let span = DateInterval(start: start, end: max(start, time))
        pendingSpan = pendingSpan.map { DateInterval(start: min($0.start, span.start), end: max($0.end, span.end)) } ?? span
        onResolvedRows?(resolved)
    }

    static func diagnosticName(_ name: String) -> String? {
        guard !name.isEmpty, name.count <= 32, !name.contains("/"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return name
    }

    static func gapStart(previous: Date?, now: Date, resuming: Bool) -> Date? {
        guard let previous, now > previous, resuming || now.timeIntervalSince(previous) > 5 else { return nil }
        return previous
    }

    private func tick(resuming: Bool = false) {
        let delta = meter.sample()
        let now = Date()
        let gap = Self.gapStart(previous: lastReading, now: now, resuming: resuming)
        let duration = lastReading.map { now.timeIntervalSince($0) } ?? 1
        lastReading = now
        if gap != nil {
            lastSampleTime = nil
            sampleBaseline = now
            idle = IdleClock.Cached()
        }
        let tick = UsageTick(
            time: now,
            total: delta.bytes,
            packets: delta.packets,
            apps: gap == nil ? pendingApps : [:],
            relays: gap == nil ? pendingRelays : [:],
            appSpan: gap == nil ? pendingSpan : nil,
            network: gap == nil ? network.current : .other,
            secondsSinceInput: idle.secondsSinceInput(),
            gapStart: gap,
            duration: duration,
            unrecognized: gap == nil ? pendingUnrecognized : [:]
        )
        pendingApps = [:]
        pendingRelays = [:]
        pendingUnrecognized = [:]
        pendingSpan = nil
        onTick?(tick)
    }
}
