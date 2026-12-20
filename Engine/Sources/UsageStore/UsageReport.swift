import Foundation
import GRDB
import MonitorEngine

public enum UsageScope: String, CaseIterable, Sendable {
    case all = "All data"
    case hotspot = "Hotspot"
    case background = "While away"
}

public struct Traffic: Sendable, Equatable {
    public var bytes = ByteCounts.zero
    public var hotspot = ByteCounts.zero
    public var idle = ByteCounts.zero

    public init(bytes: ByteCounts = .zero, hotspot: ByteCounts = .zero, idle: ByteCounts = .zero) {
        self.bytes = bytes
        self.hotspot = hotspot
        self.idle = idle
    }

    public subscript(scope: UsageScope) -> ByteCounts {
        switch scope {
        case .all: bytes
        case .hotspot: hotspot
        case .background: idle
        }
    }

    public static func += (left: inout Traffic, right: Traffic) {
        left.bytes += right.bytes
        left.hotspot += right.hotspot
        left.idle += right.idle
    }
}

public struct SourceUsage: Identifiable, Sendable {
    public let identity: AppIdentity
    public var traffic = Traffic()
    public var id: String { identity.key }
}

public struct UsageGroup: Sendable {
    public private(set) var total = Traffic()
    public private(set) var sources: [String: SourceUsage] = [:]

    public init() {}

    mutating func add(_ identity: AppIdentity, _ traffic: Traffic) {
        total += traffic
        sources[identity.key, default: SourceUsage(identity: identity)].traffic += traffic
    }

    public func ranked(_ scope: UsageScope = .all) -> [SourceUsage] {
        sources.values.filter { !$0.traffic[scope].isZero }.sorted {
            let a = $0.traffic[scope].total, b = $1.traffic[scope].total
            return a == b ? $0.id < $1.id : a > b
        }
    }

    /// Prefer a real application, then a named service. Uncertainty is shown separately.
    public func leader(_ scope: UsageScope = .all) -> SourceUsage? {
        let candidates = ranked(scope).filter { $0.identity.isIdentified }
        return candidates.first { $0.identity.kind == .app } ?? candidates.first
    }

    public func unclear(_ scope: UsageScope = .all) -> ByteCounts {
        sources.values.filter { !$0.identity.isIdentified }.reduce(.zero) { $0 + $1.traffic[scope] }
    }
}

public struct UsageReport: Sendable {
    public enum Grouping: Sendable { case period, day, hour }
    public let interval: DateInterval
    public let grouping: Grouping
    public let appKey: String?
    public private(set) var all = UsageGroup()
    /// Times covered by offline repairs. Older repairs recorded just the end.
    public fileprivate(set) var estimateStart: Date?
    public fileprivate(set) var estimateEnd: Date?
    public fileprivate(set) var groups: [Date: UsageGroup] = [:]
    public fileprivate(set) var minutes: [Date: ByteCounts] = [:]
    public fileprivate(set) var gaps: [RecordingGap] = []
    private let calendar: Calendar

    public init(_ interval: DateInterval, grouping: Grouping = .period, appKey: String? = nil,
                calendar: Calendar = .current) {
        self.interval = interval
        self.grouping = grouping
        self.appKey = appKey
        self.calendar = calendar
    }

    fileprivate func group(at date: Date) -> Date? {
        switch grouping {
        case .period: nil
        case .day: calendar.startOfDay(for: date)
        case .hour: calendar.dateInterval(of: .hour, for: date)?.start
        }
    }

    fileprivate mutating func add(_ identity: AppIdentity, _ traffic: Traffic, group: Date?) {
        all.add(identity, traffic)
        if let group { groups[group, default: UsageGroup()].add(identity, traffic) }
    }

    /// Half-open ranges keep the grace period on the correct side of midnight.
    public func adding(_ pending: [MinuteSummary]) -> Self {
        var report = self
        for entry in pending where entry.minute >= interval.start && entry.minute < interval.end {
            let group = group(at: entry.minute)
            if appKey == nil {
                if grouping == .hour { report.minutes[entry.minute, default: .zero] += entry.total }
                if let gap = entry.gap { report.gaps.append(gap) }
                if let group, report.groups[group] == nil { report.groups[group] = UsageGroup() }
            }
            for (app, bytes) in entry.apps where appKey == nil || app.key == appKey {
                let traffic = Traffic(bytes: bytes, hotspot: entry.network == .hotspot ? bytes : .zero, idle: entry.idle ? bytes : .zero)
                report.add(app, traffic, group: group)
            }
        }
        return report
    }
}

extension UsageDatabase {
    /// One read transaction per report. For all-time summaries, aggregate in
    /// SQLite before crossing into Swift, regardless of the length of history.
    public func report(in interval: DateInterval, grouping: UsageReport.Grouping = .period,
                       appKey: String? = nil) throws -> UsageReport {
        try read { db in
            var report = UsageReport(interval, grouping: grouping, appKey: appKey, calendar: calendar)
            if let appKey {
                let startKey = "estimate_start." + appKey, endKey = "estimate_end." + appKey
                let rows = try Row.fetchAll(db, sql: "SELECT key, value FROM meta WHERE key IN (?, ?)",
                                            arguments: [startKey, endKey])
                let dates = Dictionary(uniqueKeysWithValues: rows.map {
                    ($0["key"] as String, Date(timeIntervalSince1970: $0["value"]))
                })
                if let end = dates[endKey], end > interval.start, (dates[startKey] ?? .distantPast) < interval.end {
                    report.estimateStart = dates[startKey]
                    report.estimateEnd = end
                }
            }
            let grouped = grouping != .period
            let time = grouped ? "u.hour" : "min(u.hour)"
            let condition = appKey == nil ? "" : " AND apps.key = ?"
            var args: StatementArguments = [NetworkKind.hotspot.storageCode, NetworkKind.hotspot.storageCode]
            args += Self.bounds(interval)
            if let appKey { args += [appKey] }
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT apps.*, \(time) AS stamp,
                    sum(u.bytes_down) AS down, sum(u.bytes_up) AS up,
                    sum(CASE WHEN u.network = ? THEN u.bytes_down ELSE 0 END) AS hd,
                    sum(CASE WHEN u.network = ? THEN u.bytes_up ELSE 0 END) AS hu,
                    sum(u.idle_down) AS idown, sum(u.idle_up) AS iup
                FROM usage_hour u JOIN apps ON apps.id = u.app_id
                WHERE u.hour >= ? AND u.hour < ? \(condition)
                GROUP BY \(grouped ? "u.hour, " : "")u.app_id
                """, arguments: args)
            var identities: [Int64: AppIdentity] = [:]
            var dates: [Int64: Date] = [:]
            while let row = try cursor.next() {
                let id: Int64 = row["id"]
                let identity = identities[id] ?? AppRecord(row: row).identity
                identities[id] = identity
                let stamp: Int64 = row["stamp"]
                if grouped && dates[stamp] == nil { dates[stamp] = report.group(at: Date(timeIntervalSince1970: Double(stamp))) }
                let traffic = Traffic(bytes: ByteCounts(row),
                                      hotspot: ByteCounts(down: row["hd"], up: row["hu"]),
                                      idle: ByteCounts(down: row["idown"], up: row["iup"]))
                report.add(identity, traffic, group: dates[stamp])
            }
            if grouped && appKey == nil {
                for stamp in try Int64.fetchAll(db, sql: "SELECT DISTINCT hour FROM total_hour WHERE hour >= ? AND hour < ?", arguments: Self.bounds(interval)) {
                    if let group = report.group(at: Date(timeIntervalSince1970: Double(stamp))), report.groups[group] == nil {
                        report.groups[group] = UsageGroup()
                    }
                }
            }
            if grouping == .hour && appKey == nil {
                let minutes = try Row.fetchAll(db, sql: """
                    SELECT minute, sum(bytes_down) AS down, sum(bytes_up) AS up
                    FROM total_minute WHERE minute >= ? AND minute < ? GROUP BY minute
                    """, arguments: Self.bounds(interval))
                for row in minutes {
                    report.minutes[Date(timeIntervalSince1970: row["minute"])] = ByteCounts(row)
                }
                report.gaps = try Self.gaps(db, in: interval)
            }
            return report
        }
    }

    static func gaps(_ db: Database, in interval: DateInterval) throws -> [RecordingGap] {
        try Row.fetchAll(db, sql: """
            SELECT previous, observed, inferred, bytes_down AS down, bytes_up AS up
            FROM recording_gap WHERE observed >= ? AND observed < ? ORDER BY observed
            """, arguments: Self.bounds(interval)).map { row in
                RecordingGap(previous: Date(timeIntervalSince1970: row["previous"]),
                             observed: Date(timeIntervalSince1970: row["observed"]),
                             bytes: ByteCounts(row), inferred: row["inferred"])
            }
    }
}

public extension Calendar {
    /// Actual local hours, including both occurrences of the repeated fall hour.
    func usageHours(in day: DateInterval) -> [Date] {
        var result: [Date] = []
        var hour = day.start
        while hour < day.end {
            result.append(hour)
            guard let next = dateInterval(of: .hour, for: hour)?.end, next > hour else { break }
            hour = next
        }
        return result
    }
}
