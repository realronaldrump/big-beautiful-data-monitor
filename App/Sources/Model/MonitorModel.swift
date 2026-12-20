import AppKit
import Observation
import OSLog
import MonitorEngine
import UsageStore

enum MainTab: String, CaseIterable, Identifiable {
    case now = "Now"
    case day = "Day"
    case month = "Month"
    case apps = "Apps"
    var id: String { rawValue }
}

/// One second of the popover's live ribbon.
struct RibbonPoint: Sendable {
    let time: Date
    let down: Double
    let up: Double
    /// The app that moved the most around this second, for the ribbon's color.
    let colorKey: String?
}

/// An app moving data right now, with its recent rate in bytes per second.
struct LiveApp: Identifiable, Equatable {
    let identity: AppIdentity
    var down: Double
    var up: Double
    var lastActive: Date
    var id: String { identity.key }
    var rate: Double { down + up }
}

struct DetailSelection: Identifiable {
    let identity: AppIdentity
    var period = UsagePeriod(kind: .day)
    var scope = UsageScope.all
    var hour: Date?
    var id: String { identity.key }
}

/// Everything the menu bar, popover and window show. Lives on the main thread; the engine,
/// recorder and database do their work on their own queues and are read once a second.
@MainActor @Observable
final class MonitorModel {
    // MARK: Live state

    private(set) var today = ByteCounts.zero
    /// Today per app (stored minutes plus the minute in progress), by app key.
    private(set) var todayByApp: [String: ByteCounts] = [:]
    private(set) var pending: [MinuteSummary] = []
    private(set) var todayGroup = UsageGroup()
    private(set) var storageWarning: String?
    private(set) var readWarning: String?
    var warning: String? { storageWarning ?? readWarning ?? (perAppAvailable ? nil : "App activity unavailable · Totals still count") }
    private(set) var ribbon: [RibbonPoint] = []
    private(set) var ribbonScale: Double = MonitorModel.ribbonFloor
    /// Apps moving data now, in a stable order (new arrivals join at the end).
    private(set) var liveApps: [LiveApp] = []
    struct LiveReading: Equatable {
        var level: Double = 0
        var rate = ByteCounts.zero
    }

    // The AppKit status button polls this value even when no SwiftUI surface
    // is visible. Publishing it to a covered window would wake its entire view graph.
    @ObservationIgnored private(set) var menuReading = LiveReading()
    private(set) var displayedReading = LiveReading()
    var currentRate: ByteCounts { displayedReading.rate }
    var menuLevel: Double { displayedReading.level }
    /// False when `nettop`'s format changed after a macOS update: totals still work, apps do not.
    private(set) var perAppAvailable = true
    /// Bumps after each saved minute and after a reset, so history views reload.
    private(set) var dataVersion = 0
    private(set) var identities: [String: AppIdentity] = [:]

    // MARK: Navigation

    var mainTab: MainTab = .now
    var shownDay = Date()
    var detail: DetailSelection?
    var overviewScope = UsageScope.all

    func showDetails(_ identity: AppIdentity, period: UsagePeriod = UsagePeriod(kind: .day),
                     scope: UsageScope = .all, hour: Date? = nil) {
        if identity.key == Self.allApps.key {
            mainTab = .apps
            overviewPeriod = period
            overviewScope = scope
        } else {
            detail = DetailSelection(identity: identity, period: period, scope: scope, hour: hour)
        }
    }
    /// The Apps overview's period. Its kind (and a custom range) is remembered between launches;
    /// a day, week, month or year always reopens on the current one.
    var overviewPeriod = MonitorModel.savedOverviewPeriod() {
        didSet { Self.saveOverviewPeriod(overviewPeriod) }
    }

    // MARK: Visibility (drives sampling rates and animation)

    var isPopoverOpen = false { didSet { if oldValue != isPopoverOpen { visibilityChanged() } } }
    var isWindowVisible = false { didSet { if oldValue != isWindowVisible { visibilityChanged() } } }
    var isAnythingVisible: Bool { isPopoverOpen || isWindowVisible }

    // MARK: Settings (only three)

    var showSpeedInMenuBar: Bool {
        didSet {
            UserDefaults.standard.set(showSpeedInMenuBar, forKey: "showSpeedInMenuBar")
            onMenuBarChange?()
        }
    }
    var opensAtLogin: Bool {
        didSet {
            guard opensAtLogin != LoginItem.isEnabled else { return }
            LoginItem.set(opensAtLogin)
            opensAtLogin = LoginItem.isEnabled
        }
    }

    // MARK: Plumbing

    let recorder: UsageRecorder
    let visuals = AppVisuals()
    var onMenuBarChange: (() -> Void)?

    static let allApps = AppIdentity(key: "system.all", displayName: "All apps", kind: .system, symbolName: "square.grid.2x2")
    static let ribbonFloor: Double = 60_000

    private var storedToday: UsageReport?
    private var loadedVersion = -1
    private var historyNeedsDisplay = false
    private var refreshing = false
    private var retryReadAt = Date.distantPast
    private var timer: Timer?
    private var slowDownItem: DispatchWorkItem?

    init() {
        var url = UsageDatabase.defaultURL
        #if DEBUG
        // Development builds can point at a scratch database: -databasePath /path/to/Usage.sqlite
        if let path = UserDefaults.standard.string(forKey: "databasePath") { url = URL(filePath: path) }
        #endif
        let database: UsageDatabase?
        do {
            database = try UsageDatabase(url: url)
        } catch {
            // Degrade quietly: live numbers still work without history.
            Log.storage.error("Could not open the database at \(url.path, privacy: .public): \(String(describing: error), privacy: .public)")
            database = nil
        }
        recorder = UsageRecorder(engine: UsageEngine(perAppInterval: 10), database: database, retryURL: url)
        showSpeedInMenuBar = UserDefaults.standard.object(forKey: "showSpeedInMenuBar") as? Bool ?? true
        opensAtLogin = LoginItem.isEnabled

        recorder.onSaved = { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        recorder.engine.onPerAppStatus = { [weak self] status in
            let available: Bool
            switch status {
            case .unsupportedFormat, .restarting: available = false
            case .running: available = true
            case .stopped: return
            }
            Task { @MainActor in
                guard let self, self.perAppAvailable != available else { return }
                self.perAppAvailable = available
                self.onMenuBarChange?()
            }
        }
        #if DEBUG
        recorder.engine.resolver.logUnknown = { name in Log.engine.debug("Unrecognized app: \(name, privacy: .public)") }
        #endif
        recorder.onError = { [weak self] error in
            Log.storage.error("Storage error: \(String(describing: error), privacy: .private)")
            Task { @MainActor in
                self?.storageWarning = "History needs attention · Retrying automatically"
                self?.onMenuBarChange?()
            }
        }
        recorder.onRecovered = { [weak self] in
            Task { @MainActor in self?.storageWarning = nil; self?.tick() }
        }
    }

    func start() {
        if let records = try? recorder.database?.allApps() {
            recorder.engine.resolver.rememberApps(records.map(\.identity))
            visuals.preload(records)
            for record in records { identities[record.identity.key] = record.identity }
        }
        recorder.start()
        tick()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Generous tolerance lets macOS batch this wakeup with others.
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// On quit: stop sampling and save the minute in progress.
    func stop() {
        timer?.invalidate()
        recorder.stop()
    }

    /// The Mac is going to sleep: sampling stops (and the minute in progress is saved).
    func sleep() {
        recorder.stop()
    }

    func wake() {
        recorder.start()
        menuReading = LiveReading()
        liveApps = []
        ribbonScale = Self.ribbonFloor
        tick()
    }

    func resetData() {
        do {
            try recorder.reset()
        } catch {
            storageWarning = "Couldn’t reset history · Please try again"
            onMenuBarChange?()
            return
        }
        storageWarning = nil
        readWarning = nil
        storedToday = nil
        todayGroup = UsageGroup()
        pending = []
        today = .zero
        todayByApp = [:]
        identities = [:]
        liveApps = []
        ribbon = []
        menuReading = LiveReading()
        displayedReading = LiveReading()
        ribbonScale = Self.ribbonFloor
        detail = nil
        shownDay = Date()
        overviewPeriod = UsagePeriod(kind: .day)
        overviewScope = .all
        UserDefaults.standard.removeObject(forKey: "dismissedMoments")
        loadedVersion = -1
        historyNeedsDisplay = false
        dataVersion += 1
        retryReadAt = .distantPast
        tick()
    }

    func identity(forKey key: String) -> AppIdentity? {
        key == Self.allApps.key ? Self.allApps : identities[key]
    }

    func showToday() {
        shownDay = Date()
        mainTab = .day
    }

    func query<T: Sendable>(_ body: @escaping @Sendable (UsageDatabase) throws -> T) async -> T? {
        let recorder = self.recorder
        do {
            let (version, value) = try await Task.detached(priority: .userInitiated) {
                try recorder.read(body)
            }.value
            guard !Task.isCancelled, version == loadedVersion else { return nil }
            return value
        } catch {
            if !Task.isCancelled { reportReadFailure(error) }
            return nil
        }
    }

    private func reportReadFailure(_ error: Error) {
        Log.storage.error("Could not read history: \(String(describing: error), privacy: .private)")
        readWarning = "History temporarily unavailable · Retrying"
        retryReadAt = Date().addingTimeInterval(15)
        onMenuBarChange?()
    }

    // MARK: - Every second

    private func tick() {
        let now = Date()
        let live = recorder.live

        // Menu bar: the wave eases toward the last couple of seconds' activity.
        menuReading.rate = live.currentRate(now: now)
        menuReading.level += (Self.level(forRate: Double(menuReading.rate.total)) - menuReading.level) * 0.45
        onMenuBarChange?()

        let day = Calendar.current.dateInterval(of: .day, for: now)!
        // Keep the stored day warm for a quick reopen. Skip open-minute
        // reconciliation and all per-second SwiftUI writes while hidden.
        if storedToday?.interval != day || recorder.committedVersion != loadedVersion || readWarning != nil {
            if !refreshing && now >= retryReadAt { reloadStored(day) }
        }
        guard isAnythingVisible else { return }
        displayedReading = menuReading
        let snapshot = recorder.snapshot
        if snapshot.version == loadedVersion && storedToday?.interval == day {
            updateTotals(snapshot)
        } else if recorder.database == nil {
            storedToday = UsageReport(day)
            updateTotals(snapshot)
        }
        if isPopoverOpen { updateRibbon(live, now: now) }
        if isPopoverOpen || mainTab == .now { updateLiveApps(live, now: now) }
    }

    /// 0 when idle, about 0.6 at 1 MB/s, 1 at 50 MB/s: a log scale, so small activity still shows.
    static func level(forRate bytesPerSecond: Double) -> Double {
        min(1, max(0, log10(1 + bytesPerSecond / 1_000) / log10(1 + 50_000)))
    }

    private func updateRibbon(_ live: LiveBuffer, now: Date) {
        let samples = Array(live.recent(62, now: now))
        var points: [RibbonPoint] = []
        points.reserveCapacity(samples.count)
        // A per-app sample covers the seconds before it, so seconds without one take the color of the next one.
        var nextColor: String?
        var colors = [String?](repeating: nil, count: samples.count)
        for index in samples.indices.reversed() {
            if let top = samples[index].apps.max(by: { $0.value.total < $1.value.total })?.key { nextColor = top.key }
            colors[index] = nextColor
        }
        let firstKnown = colors.compactMap { $0 }.last
        for (index, sample) in samples.enumerated() {
            for app in sample.apps.keys where identities[app.key] == nil { identities[app.key] = app }
            let rate = sample.rate
            points.append(RibbonPoint(time: sample.time, down: Double(rate.down), up: Double(rate.up),
                                      colorKey: perAppAvailable ? (colors[index] ?? firstKnown) : Self.allApps.key))
        }
        ribbon = points
        let peak = points.reduce(0) { max($0, $1.down, $1.up) }
        let target = max(Self.ribbonFloor, peak * 1.15)
        ribbonScale += (target - ribbonScale) * (target > ribbonScale ? 0.6 : 0.2)
    }

    private func updateLiveApps(_ live: LiveBuffer, now: Date) {
        let window: TimeInterval = 12
        guard perAppAvailable else {
            let total = live.recent(window, now: now).reduce(ByteCounts.zero) { $0 + $1.total }
            liveApps = total.isZero ? [] : [LiveApp(identity: Self.allApps, down: Double(total.down) / window,
                                                    up: Double(total.up) / window, lastActive: now)]
            return
        }
        // A bundle update can briefly leave two paths for the same key in the buffer.
        // Coalesce before drawing so each bubble has a unique, stable identity.
        let recent = Dictionary(live.apps(over: window, now: now).map { ($0.app.key, $0) },
                                uniquingKeysWith: { a, b in (app: a.app, bytes: a.bytes + b.bytes) })
        var updated: [LiveApp] = []
        for var app in liveApps where app.id != Self.allApps.key {
            let bytes = recent[app.id]?.bytes ?? .zero
            app.down = Double(bytes.down) / window
            app.up = Double(bytes.up) / window
            if bytes.total >= 2_000 { app.lastActive = now }
            // Linger a little after going quiet, so icons do not flicker in and out.
            if now.timeIntervalSince(app.lastActive) < 8 { updated.append(app) }
        }
        let present = Set(updated.map(\.id))
        for entry in recent.values.sorted(by: { $0.bytes.total > $1.bytes.total }) where entry.bytes.total >= 2_000 && !present.contains(entry.app.key) {
            updated.append(LiveApp(identity: entry.app, down: Double(entry.bytes.down) / window,
                                   up: Double(entry.bytes.up) / window, lastActive: now))
        }
        liveApps = updated
    }

    // MARK: - Stored totals

    private func updateTotals(_ snapshot: RecordingSnapshot) {
        pending = snapshot.pending
        todayGroup = storedToday?.adding(pending).all ?? UsageGroup()
        today = todayGroup.total.bytes
        todayByApp = todayGroup.sources.mapValues(\.traffic.bytes)
        for row in todayGroup.sources.values where identities[row.id] == nil { identities[row.id] = row.identity }
        if historyNeedsDisplay {
            historyNeedsDisplay = false
            dataVersion += 1
        }
    }

    private func reloadStored(_ day: DateInterval) {
        refreshing = true
        let recorder = self.recorder
        Task {
            defer { refreshing = false }
            do {
                let (version, report) = try await Task.detached(priority: .utility) {
                    try recorder.read { try $0.report(in: day) }
                }.value
                guard version == recorder.committedVersion, day == Calendar.current.dateInterval(of: .day, for: Date()) else { return }
                if let old = storedToday?.interval, old.start != day.start {
                    if old.start <= shownDay && shownDay < old.end { shownDay = day.start }
                    if ![UsagePeriod.Kind.custom, .allTime].contains(overviewPeriod.kind),
                       old.start <= overviewPeriod.anchor && overviewPeriod.anchor < old.end {
                        overviewPeriod = UsagePeriod(kind: overviewPeriod.kind)
                    }
                }
                storedToday = report
                loadedVersion = version
                historyNeedsDisplay = true
                readWarning = nil
                if isAnythingVisible {
                    let snapshot = recorder.snapshot
                    if snapshot.version == version { updateTotals(snapshot) }
                }
            } catch { reportReadFailure(error) }
        }
    }

    // MARK: - Overview period

    private static func savedOverviewPeriod() -> UsagePeriod {
        let defaults = UserDefaults.standard
        let kind = defaults.string(forKey: "overviewPeriod").flatMap(UsagePeriod.Kind.init(rawValue:)) ?? .month
        guard kind == .custom else { return UsagePeriod(kind: kind) }
        guard let first = defaults.object(forKey: "overviewFirstDay") as? Date,
              let last = defaults.object(forKey: "overviewLastDay") as? Date else {
            // No saved range: the last seven days.
            return .days(Calendar.current.date(byAdding: .day, value: -6, to: Date())!, through: Date())
        }
        return .days(first, through: last)
    }

    private static func saveOverviewPeriod(_ period: UsagePeriod) {
        let defaults = UserDefaults.standard
        defaults.set(period.kind.rawValue, forKey: "overviewPeriod")
        guard period.kind == .custom else { return }
        defaults.set(period.anchor, forKey: "overviewFirstDay")
        defaults.set(period.lastDay, forKey: "overviewLastDay")
    }

    // MARK: - Sampling rate

    /// Apps are sampled every second while anything is on screen, every 10 seconds otherwise.
    /// Slowing down waits a little, so quickly reopening the popover does not restart nettop twice.
    private func visibilityChanged() {
        slowDownItem?.cancel()
        if isAnythingVisible {
            recorder.engine.setPerAppInterval(1)
            tick()
        } else {
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isAnythingVisible else { return }
                    self.recorder.engine.setPerAppInterval(10)
                }
            }
            slowDownItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: item)
        }
    }
}

enum Log {
    static let storage = Logger(subsystem: "com.davisdeaton.BigBeautifulDataMonitor", category: "storage")
    static let engine = Logger(subsystem: "com.davisdeaton.BigBeautifulDataMonitor", category: "engine")
}
