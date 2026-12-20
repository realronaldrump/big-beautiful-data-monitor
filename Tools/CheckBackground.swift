import AppKit
import Observation
import Synchronization
@testable import MonitorEngine

/// Runs against the real observable model with a temporary database and
/// deterministic readings. Never starts a real sampler or touches login items.
@main @MainActor
enum CheckBackground {
    static func main() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let path = folder.appending(path: "Usage.sqlite").path
        UserDefaults.standard.register(defaults: ["databasePath": path])
        defer { try? FileManager.default.removeItem(at: folder) }

        let model = MonitorModel()
        precondition(model.recorder.database?.url?.path == path)
        let app = AppIdentity(key: "test", displayName: "Test", kind: .system)
        let bytes = ByteCounts(down: 4_000_000, up: 500_000)
        let reading = UsageTick(time: Date(), total: bytes, packets: .zero, apps: [app: bytes],
                                relays: [:], appSpan: nil, network: .wifi, secondsSinceInput: 0)
        model.isWindowVisible = true
        for _ in 0..<200 where model.dataVersion == 0 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(model.dataVersion > 0)
        model.isWindowVisible = false
        let changes = Mutex(false)
        withObservationTracking {
            _ = model.currentRate
            _ = model.menuLevel
            _ = model.today
            _ = model.todayGroup
            _ = model.pending
            _ = model.liveApps
            _ = model.ribbon
            _ = model.dataVersion
        } onChange: {
            changes.withLock { $0 = true }
        }

        var updates = 0
        model.onMenuBarChange = { updates += 1 }
        model.recorder.engine.onTick?(reading)
        model.recorder.onSaved?([])
        for _ in 0..<200 where updates == 0 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(updates > 0, "Background menu bar did not refresh")
        precondition(model.menuReading.rate == bytes && model.menuReading.level > 0)
        guard !changes.withLock({ $0 }) else {
            print("FAIL: A hidden window received a presentation update")
            exit(1)
        }
        model.isPopoverOpen = true
        precondition(model.currentRate == bytes && model.today == bytes)
        precondition(model.ribbon.last?.down == Double(bytes.down))
        model.isPopoverOpen = false
        let version = model.dataVersion
        let refreshes = updates
        model.recorder.flush()
        for _ in 0..<200 where updates == refreshes { try await Task.sleep(for: .milliseconds(10)) }
        precondition(updates > refreshes && model.dataVersion == version)
        model.isWindowVisible = true
        for _ in 0..<200 where !model.pending.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(model.today == bytes && model.pending.isEmpty && model.dataVersion > 1)
        precondition(model.todayByApp[app.key] == bytes && model.liveApps.contains { $0.id == app.key })
        print("PASS: Hidden view stays quiet, menu bar updates and reopening reflects the saved reading once.")
    }
}
