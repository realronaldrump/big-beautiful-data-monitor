import Foundation
import MonitorEngine

/// A commit counter and everything still in memory, captured together. A query
/// that observes a newer commit must refresh before using this overlay.
public struct RecordingSnapshot: Sendable {
    public let version: Int
    public let pending: [MinuteSummary]
}

public final class UsageRecorder: @unchecked Sendable {
    public let engine: UsageEngine
    public var database: UsageDatabase? { lock.withLock { store } }
    public var onTick: (@Sendable (UsageTick) -> Void)?
    public var onSaved: (@Sendable ([MinuteSummary]) -> Void)?
    public var onError: (@Sendable (Error) -> Void)?
    public var onRecovered: (@Sendable () -> Void)?

    private let lock = NSLock()
    private var ledger = MinuteLedger()
    private var buffer = LiveBuffer()
    private var store: UsageDatabase?
    private let url: URL?
    private var version = 0
    private var pending: [MinuteSummary] = []
    private let writeQueue = DispatchQueue(label: "usage.recorder.write", qos: .utility)
    // The following state belongs to writeQueue.
    private var journalID: Int64?
    private var retry: DispatchWorkItem?
    private var started = false
    private var degraded = false
    private var unreadJournal = false

    private struct Journal: Codable {
        let id: Int64
        let minutes: [MinuteSummary]
    }

    private var journalURL: URL? { url?.appendingPathExtension("pending") }

    public init(engine: UsageEngine, database: UsageDatabase?, retryURL: URL? = nil) {
        self.engine = engine
        store = database
        url = database?.url ?? retryURL
        if let path = journalURL, FileManager.default.fileExists(atPath: path.path) {
            do {
                let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: path))
                journalID = journal.id
                pending = journal.minutes
            } catch {
                unreadJournal = true
            }
        }
        engine.onTick = { [weak self] tick in self?.receive(tick) }
    }

    public func start() {
        writeQueue.sync {
            guard !started else { return }
            started = true
            drain()
            engine.start()
        }
    }

    public func stop() {
        engine.stop()
        writeQueue.sync {
            started = false
            retry?.cancel()
            retry = nil
        }
        flush()
    }

    /// Stop incoming samples, order erasure behind any queued writes, then
    /// discard the open ledger and re-prime all counters only after success.
    public func reset() throws {
        engine.stop()
        try writeQueue.sync {
            defer { if started { engine.start() } }
            guard let database else { throw CocoaError(.fileWriteUnknown) }
            if let path = journalURL, FileManager.default.fileExists(atPath: path.path) {
                try FileManager.default.removeItem(at: path)
            }
            do { try database.reset() } catch {
                try? persistPending()
                throw error
            }
            lock.withLock {
                buffer = LiveBuffer()
                ledger = MinuteLedger()
                pending = []
                version += 1
            }
            journalID = nil
            unreadJournal = false
            retry?.cancel()
            retry = nil
            engine.resetBaseline()
            recovered()
        }
    }

    public func flush() {
        lock.withLock {
            let closed = ledger.close()
            pending.append(contentsOf: closed)
        }
        writeQueue.sync { drain() }
    }

    public var live: LiveBuffer { lock.withLock { buffer } }
    /// Check cache freshness without reconciling the minutes still in progress.
    public var committedVersion: Int { lock.withLock { version } }
    public var snapshot: RecordingSnapshot {
        lock.withLock { RecordingSnapshot(version: version, pending: pending + ledger.openMinutes) }
    }
    public var unsaved: (total: ByteCounts, apps: [AppIdentity: ByteCounts]) { snapshot.pending.totals }

    /// History readers and the commit handoff share a serial queue. UI queries
    /// run from a background task and never race the in-memory version change.
    public func read<T>(_ body: (UsageDatabase) throws -> T) throws -> (Int, T) {
        try writeQueue.sync {
            guard let database else { throw CocoaError(.fileReadUnknown) }
            return (lock.withLock { version }, try body(database))
        }
    }

    private func receive(_ tick: UsageTick) {
        let ready = lock.withLock {
            buffer.append(tick)
            let minutes = ledger.add(tick)
            pending.append(contentsOf: minutes)
            return !minutes.isEmpty
        }
        if ready { writeQueue.async { [self] in drain() } }
        onTick?(tick)
    }

    private func persistPending() throws {
        guard let journalURL, !unreadJournal else { return }
        let minutes = lock.withLock { pending }
        guard !minutes.isEmpty else { return }
        let id = journalID ?? Int64.random(in: 1...Int64.max)
        try JSONEncoder().encode(Journal(id: id, minutes: minutes)).write(to: journalURL, options: .atomic)
        journalID = id
    }

    private func drain() {
        do {
            if database == nil, let url {
                let reopened = try UsageDatabase(url: url)
                lock.withLock { store = reopened; version += 1 }
                onSaved?([])
            }
            guard let database else { throw CocoaError(.fileWriteUnknown) }
            let minutes = lock.withLock { pending }
            if !minutes.isEmpty {
                try database.commit(minutes, recoveryID: journalID)
                lock.withLock {
                    pending.removeFirst(minutes.count)
                    version += 1
                }
                if journalID != nil, let journalURL {
                    journalID = nil
                    try? FileManager.default.removeItem(at: journalURL)
                }
                onSaved?(minutes)
            }
            if !minutes.isEmpty || degraded { try database.upkeep() }
            if unreadJournal { throw CocoaError(.fileReadCorruptFile) }
            recovered()
        } catch {
            degraded = true
            onError?(error)
            do { try persistPending() } catch { onError?(error) }
            guard started, retry == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                self?.retry = nil
                self?.drain()
            }
            retry = item
            writeQueue.asyncAfter(deadline: .now() + 15, execute: item)
        }
    }

    private func recovered() {
        guard degraded else { return }
        degraded = false
        onRecovered?()
    }
}
