import Foundation
import GRDB
import Testing
@testable import MonitorEngine
@testable import UsageStore

@Suite struct RecordingTests {
    let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Denver")!
        return c
    }()
    var noon: Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 12))! }

    func db() throws -> UsageDatabase {
        let now = noon
        return try UsageDatabase(inMemoryWith: calendar, now: { now })
    }

    func tick(_ date: Date, _ down: UInt64, up: UInt64 = 0, app: UInt64 = 0,
              network: NetworkKind = .wifi, gap: Date? = nil, span: DateInterval? = nil) -> UsageTick {
        UsageTick(time: date, total: ByteCounts(down: down, up: up), packets: .zero,
                  apps: app > 0 ? [safari: ByteCounts(down: app, up: up)] : [:], relays: [:], appSpan: span,
                  network: network, secondsSinceInput: 0, gapStart: gap)
    }

    @Test func gapCountedOnceOutsideLiveAndIdle() throws {
        let database = try db()
        let previous = noon.addingTimeInterval(-20_000)
        let gap = tick(noon, 32_000_000_000, up: 100, network: .hotspot, gap: previous)
        var buffer = LiveBuffer()
        buffer.append(tick(previous, 3_000))
        buffer.append(gap)
        #expect(buffer.isEmpty)
        var ledger = MinuteLedger()
        let saved = ledger.add(gap)
        #expect(saved.count == 1)
        #expect(saved.first?.network == .other)
        #expect(saved.first?.apps[.gap] == gap.total)
        #expect(ledger.unsaved.total == .zero)
        try database.save(saved)
        let day = database.day(containing: noon)
        let report = try database.report(in: day, grouping: .hour)
        #expect(report.all.total.bytes == gap.total)
        #expect(report.all.total.hotspot.isZero && report.all.total.idle.isZero)
        #expect(report.all.leader() == nil)
        #expect(report.gaps == [RecordingGap(previous: previous, observed: noon, bytes: gap.total)])
        #expect(try database.spikeMoment(day) == nil)
        #expect(try database.moments(for: noon, now: noon).first?.kind == .gap)
        try database.runMaintenance(now: noon.addingTimeInterval(32 * 86400))
        #expect(try database.report(in: day, grouping: .hour).gaps.count == 1)
        try database.reset()
        #expect(try database.report(in: day, grouping: .hour).gaps.isEmpty)
    }

    @Test func wakeAndStalledTimerAreDetectedSeparatelyFromOrdinaryTicks() {
        #expect(UsageEngine.gapStart(previous: nil, now: noon, resuming: true) == nil)
        #expect(UsageEngine.gapStart(previous: noon, now: noon.addingTimeInterval(1), resuming: false) == nil)
        #expect(UsageEngine.gapStart(previous: noon, now: noon.addingTimeInterval(1), resuming: true) == noon)
        #expect(UsageEngine.gapStart(previous: noon, now: noon.addingTimeInterval(40), resuming: false) == noon)
    }

    @Test func splitNetworksAndDelayedAppDelta() throws {
        var ledger = MinuteLedger()
        _ = ledger.add(tick(noon.addingTimeInterval(1), 40, up: 5, network: .hotspot))
        _ = ledger.add(tick(noon.addingTimeInterval(2), 60, up: 95))
        let delayed = UsageTick(time: noon.addingTimeInterval(3), total: .zero, packets: .zero,
                                apps: [safari: ByteCounts(down: 100, up: 100)], relays: [:],
                                appSpan: DateInterval(start: noon, duration: 2), network: .wifi, secondsSinceInput: 0)
        _ = ledger.add(delayed)
        let database = try db()
        let day = database.day(containing: noon)
        let live = UsageReport(day, grouping: .hour, calendar: calendar).adding(ledger.openMinutes)
        let saved = ledger.close()
        #expect(saved.count == 2)
        #expect(saved.first { $0.network == .hotspot }?.apps[safari] == ByteCounts(down: 40, up: 5))
        try database.save(saved)
        let stored = try database.report(in: day, grouping: .hour)
        #expect(live.all.total == stored.all.total)
        #expect(stored.all.total.hotspot == ByteCounts(down: 40, up: 5))
        #expect(stored.all.total.bytes == ByteCounts(down: 100, up: 100))
        #expect(stored.minutes.count == 1)
        #expect(stored.all.ranked(.hotspot).first?.identity == safari)
    }

    @Test func midnightGraceAndUnmatchedAmounts() throws {
        var ledger = MinuteLedger()
        let database = try db()
        let day = database.day(containing: noon)
        _ = ledger.add(tick(day.start.addingTimeInterval(-1), 200, app: 10))
        _ = ledger.add(tick(day.start.addingTimeInterval(1), 500, app: 60))
        let live = UsageReport(day, grouping: .hour, calendar: calendar).adding(ledger.openMinutes)
        #expect(live.all.total.bytes.down == 500)
        #expect(live.all.unclear().down == 440)
        #expect(live.all.leader()?.id == safari.key)
        #expect(live.all.sources[AppIdentity.unmatched.key]?.traffic.bytes.down == 440)
        #expect(ledger.unsaved.apps.values.reduce(.zero,+) == ledger.unsaved.total)
        try database.save(ledger.close())
        #expect(try database.report(in: day).all.total == live.all.total)
        #expect(try database.total(in: day) == live.all.total.bytes)
    }

    @Test func unknownSourceAndResidualAreDistinct() {
        var ledger = MinuteLedger()
        let sample = UsageTick(time: noon, total: .init(down: 90, up: 10), packets: .zero,
                               apps: [.unresolved: .init(down: 40, up: 7)], relays: [:], appSpan: nil,
                               network: .wired, secondsSinceInput: 0)
        _ = ledger.add(sample)
        #expect(ledger.unsaved.apps[.unresolved] == ByteCounts(down: 40, up: 7))
        #expect(ledger.unsaved.apps[.unmatched] == ByteCounts(down: 50, up: 3))
        #expect(ledger.unsaved.apps[.macSystem] == nil)
        #expect(ProcessResolver.isSpecificHelper("Google Chrome H", for: "Google Chrome"))
        #expect(!ProcessResolver.isSpecificHelper("python3", for: "Terminal"))
        #expect(FriendlyNames.lookup("backupd-helper")?.displayName == "Time Machine")
    }

    @Test func unresolvedDiagnosticsArePrivateToMinuteDetailAndNeverDoubleCount() throws {
        #expect(UsageEngine.diagnosticName("/tmp/unknown") == nil)
        #expect(UsageEngine.diagnosticName("helper\nargs") == nil)
        #expect(UsageEngine.diagnosticName("Helper Tool") == "Helper Tool")
        let db = try db()
        let day = db.day(containing: noon)
        let raw = ByteCounts(down: 3_000, up: 40)
        var ledger = MinuteLedger()
        let tick = UsageTick(time: noon.addingTimeInterval(10), total: raw, packets: .zero,
                             apps: [.unresolved: raw], relays: [:], appSpan: nil, network: .wifi, secondsSinceInput: 0,
                             unrecognized: ["Helper Tool": raw])
        _ = ledger.add(tick)
        let saved = ledger.close()
        try db.save(saved + saved)
        #expect(try db.unrecognizedSamples(in: day) == ["Helper Tool": raw + raw])
        #expect(try db.report(in: day).all.total.bytes == raw + raw)
        try db.runMaintenance(now: noon.addingTimeInterval(31 * 86400))
        #expect(try db.unrecognizedSamples(in: day).isEmpty)
        #expect(try db.report(in: day).all.unclear() == raw + raw)
        try db.save(saved)
        try db.reset()
        #expect(try db.unrecognizedSamples(in: day).isEmpty)
    }

    @Test func rotatingBackupWorkersHaveOneIdentityInLiveAndSavedHistory() throws {
        let database = try db()
        let resolver = ProcessResolver()
        var ledger = MinuteLedger()
        let day = database.day(containing: noon)
        for offset in 1...2 {
            let worker = resolver.resolve(pid: Int32.max - Int32(offset), nettopName: "bztransmit")
            let usage = UsageTick(time: noon.addingTimeInterval(Double(offset * 10)),
                                  total: .init(down: 105, up: 10_000), packets: .zero,
                                  apps: [worker.identity: .init(down: 100, up: 10_000)],
                                  relays: [:], appSpan: nil, network: .hotspot, secondsSinceInput: 600)
            _ = ledger.add(usage)
        }
        let preview = UsageReport(day, grouping: .hour, calendar: calendar).adding(ledger.openMinutes)
        try database.save(ledger.close())
        let saved = try database.report(in: day, grouping: .hour)
        for report in [preview, saved] {
            let top = try #require(report.all.leader())
            #expect(top.id == "com.backblaze.Backblaze")
            #expect(top.traffic.bytes == ByteCounts(down: 200, up: 20_000))
            #expect(top.traffic.hotspot == top.traffic.bytes && top.traffic.idle == top.traffic.bytes)
            #expect(report.all.unclear() == ByteCounts(down: 10, up: 0))
            #expect(report.groups[noon]?.leader()?.id == top.id)
        }
    }

    @Test func repairNoteIsLimitedToTheAffectedAppAndTimeRange() throws {
        let url = temporaryDatabaseURL()
        let database = try UsageDatabase(url: url, calendar: calendar)
        let writer = try DatabaseQueue(path: url.path)
        let key = "com.backblaze.Backblaze"
        try writer.write { db in
            try db.execute(sql: "INSERT INTO meta VALUES (?, ?)",
                           arguments: ["estimate_end." + key, Int64(noon.timeIntervalSince1970)])
        }
        let day = database.day(containing: noon)
        #expect(try database.report(in: day, appKey: key).estimateEnd == noon)
        #expect(try database.report(in: day, appKey: safari.key).estimateEnd == nil)
        #expect(try database.report(in: DateInterval(start: noon, duration: 3600), appKey: key).estimateEnd == nil)
        try writer.write { db in
            try db.execute(sql: "INSERT INTO meta VALUES (?, ?)",
                           arguments: ["estimate_start." + key, Int64(noon.timeIntervalSince1970) - 3600])
        }
        #expect(try database.report(in: day, appKey: key).estimateStart == noon.addingTimeInterval(-3600))
        #expect(try database.report(in: DateInterval(start: day.start, duration: 3600), appKey: key).estimateEnd == nil)
        try database.reset()
        #expect(try database.report(in: day, appKey: key).estimateEnd == nil)
    }

    @Test func bothOccurrencesOfOneAMSurvive() throws {
        let database = try db()
        let first = Date(timeIntervalSince1970: 1_793_516_400)
        let second = first.addingTimeInterval(3600)
        let day = database.day(containing: first)
        let hours = calendar.usageHours(in: day)
        #expect(hours.count == 25)
        #expect(hours[1] == first && hours[2] == second)
        try database.save([summary(first, [safari: .init(down: 300, up: 10)]),
                           summary(second, [safari: .init(down: 390, up: 20)])])
        let report = try database.report(in: day, grouping: .hour)
        #expect(report.groups[first]?.total.bytes.down == 300)
        #expect(report.groups[second]?.total.bytes.down == 390)
        #expect(report.all.total.bytes == ByteCounts(down: 690, up: 30))
        let spring = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8))!
        #expect(calendar.usageHours(in: database.day(containing: spring)).count == 23)
    }

    @Test func resetDropsOpenQueuedAndLiveSamples() throws {
        let database = try db()
        let recorder = UsageRecorder(engine: UsageEngine(), database: database)
        recorder.engine.onTick?(tick(noon, 10_000))
        recorder.engine.onTick?(tick(noon.addingTimeInterval(80), 20_000))
        try recorder.reset()
        recorder.flush()
        #expect(recorder.live.isEmpty)
        #expect(recorder.unsaved.total == .zero)
        #expect(try database.total(in: database.day(containing: noon)) == .zero)
        recorder.engine.onTick?(tick(noon.addingTimeInterval(90), 123, app: 100))
        recorder.flush()
        #expect(try database.total(in: database.day(containing: noon)).down == 123)
    }

    @Test func failedWritesSurviveRestartAndReplayExactlyOnce() throws {
        let url = temporaryDatabaseURL()
        let database = try UsageDatabase(url: url, calendar: calendar)
        let journal = url.appendingPathExtension("pending")
        let writer = try DatabaseQueue(path: url.path)
        try writer.write { db in
            try db.execute(sql: "CREATE TRIGGER fail_save BEFORE INSERT ON total_minute BEGIN SELECT RAISE(ABORT, 'test failure'); END")
        }
        let recorder = UsageRecorder(engine: UsageEngine(), database: database)
        recorder.engine.onTick?(tick(noon, 23, app: 15))
        recorder.flush()
        #expect(recorder.unsaved.total.down == 23)
        let saved = try Data(contentsOf: journal)
        try writer.write { try $0.execute(sql: "DROP TRIGGER fail_save") }
        let next = UsageRecorder(engine: UsageEngine(), database: database)
        next.flush()
        #expect(next.unsaved.total.isZero)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        // Simulate a crash after COMMIT but before removing the retry file.
        try saved.write(to: journal)
        let last = UsageRecorder(engine: UsageEngine(), database: database)
        last.flush()
        #expect(try database.total(in: database.day(containing: noon)).down == 23)
    }

    @Test func idleAppAndHotspotHistoryUseSelectedDays() throws {
        let database = try db()
        try database.save([summary(noon, [safari: .init(down: 150, up: 30)], network: .hotspot, idle: true),
                           summary(noon.addingTimeInterval(3600), [chrome: .init(down: 200, up: 30)]),
                           summary(noon.addingTimeInterval(86400), [safari: .init(down: 650, up: 35)])])
        let period = database.month(containing: noon)
        let report = try database.report(in: period, grouping: .day, appKey: safari.key)
        #expect(report.all.total[.all].total == 865)
        #expect(report.all.total[.background].total == 180)
        #expect(report.all.total[.hotspot].total == 180)
        #expect(report.groups.count == 2)
        #expect(report.groups[calendar.startOfDay(for: noon)]?.total.bytes.total == 180)
        #expect(report.all.sources[chrome.key] == nil)
    }

    @Test func noMajorityIsNotCalledMostly() throws {
        let database = try db()
        try database.save([summary(noon, [safari: .init(down: 45_000_000, up: 0), chrome: .init(down: 40_000_000, up: 0),
                                          .unmatched: .init(down: 20_000_000, up: 0)], idle: true)])
        let moment = try #require(try database.awayMoment(database.day(containing: noon)))
        #expect(!moment.text.contains("mostly"))
        #expect(moment.text.contains("Safari 45 MB"))
    }

    @Test func unusualUsageNeedsEnoughPriorDays() throws {
        let database = try db()
        let day = database.day(containing: noon)
        try database.save([summary(noon, [safari: .init(down: 300_000_000, up: 0)])])
        #expect(try database.unusualMoment(day, now: day.end) == nil)
        for offset in 1...4 {
            let date = calendar.date(byAdding: .day, value: -offset, to: noon)!
            try database.save([summary(date, [safari: .init(down: 50_000_000, up: 0)])])
        }
        #expect(try database.unusualMoment(day, now: day.end)?.text.contains("250 MB") == true)
        #expect(try database.unusualMoment(day, now: noon) == nil)
    }

    @Test func periodComparisonsStopAtCompletedLocalHours() throws {
        let now = noon.addingTimeInterval(500)
        let month = UsagePeriod(kind: .month, anchor: now)
        let ranges = try #require(month.comparison(calendar: calendar, now: now))
        #expect(ranges.current.end == noon)
        #expect(calendar.component(.hour, from: ranges.previous.end) == 12)
        #expect(calendar.component(.day, from: ranges.previous.end) == 10)
        let week = try #require(UsagePeriod(kind: .week, anchor: now).comparison(calendar: calendar, now: now))
        #expect(week.previous.end == calendar.date(byAdding: .weekOfYear, value: -1, to: noon))
        #expect(UsagePeriod(kind: .allTime).comparison(calendar: calendar, now: now) == nil)
    }
}
