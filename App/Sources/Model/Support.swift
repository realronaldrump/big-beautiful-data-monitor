import Foundation
import MonitorEngine
import ServiceManagement
import UsageStore

extension UsageGroup {
    /// Sleeping or paused sampling is a different source of uncertainty from
    /// a running app whose owner the monitor couldn't resolve.
    func attributionSummary(_ scope: UsageScope = .all) -> String? {
        let gaps = sources[AppIdentity.gap.key]?.traffic[scope].total ?? 0
        let other = unclear(scope).total - gaps
        var parts: [String] = []
        if gaps > 0 { parts.append("Recording gaps \(FriendlyBytes.format(gaps))") }
        if other > 0 { parts.append("Source unclear \(FriendlyBytes.format(other))") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Launch at login through `SMAppService`, on by default.
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func set(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            // Degrade quietly: the setting simply shows as off.
            #if DEBUG
            print("Login item change failed: \(error)")
            #endif
        }
    }

    /// Turns it on once, the first time the app runs from Applications (never for development builds).
    static func enableOnFirstLaunch() {
        let key = "didSetUpLoginItem"
        guard !UserDefaults.standard.bool(forKey: key), Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        UserDefaults.standard.set(true, forKey: key)
        set(true)
    }
}

extension Date {
    /// "2 PM", "midnight", "noon": plain words for an hour.
    var hourName: String {
        let hour = Calendar.current.component(.hour, from: self)
        switch hour {
        case 0: return "midnight"
        case 12: return "noon"
        default:
            let formatter = DateFormatter()
            formatter.setLocalizedDateFormatFromTemplate("j")
            return formatter.string(from: self).replacingOccurrences(of: "\u{202F}", with: " ")
        }
    }
}
