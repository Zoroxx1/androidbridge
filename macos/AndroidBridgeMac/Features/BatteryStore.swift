import Combine
import Foundation

/// Live phone battery state displayed in the macOS menu bar and Cast Controls strip.
/// Driven purely by event-driven `battery` packets from Android (`ACTION_BATTERY_CHANGED`),
/// with zero Mac-side polling. Cleared automatically when both Wi-Fi and ADB links drop.
@MainActor
final class BatteryStore: ObservableObject {
    static let shared = BatteryStore()

    static let showInMenuBarKey = "show_phone_battery_in_menu_bar"

    @Published private(set) var level: Int? = nil
    @Published private(set) var isCharging: Bool = false
    @Published private(set) var plugged: String = "none"
    @Published private(set) var lastUpdatedAt: Date? = nil

    @Published var showInMenuBar: Bool {
        didSet {
            UserDefaults.standard.set(showInMenuBar, forKey: Self.showInMenuBarKey)
        }
    }

    private init() {
        if UserDefaults.standard.object(forKey: Self.showInMenuBarKey) == nil {
            UserDefaults.standard.set(true, forKey: Self.showInMenuBarKey)
        }
        self.showInMenuBar = UserDefaults.standard.object(forKey: Self.showInMenuBarKey) as? Bool ?? true
    }

    var isLow: Bool {
        guard let level else { return false }
        return level < 15 && !isCharging
    }

    var compactText: String? {
        guard let level else { return nil }
        return isCharging ? "⚡\(level)%" : "\(level)%"
    }

    var sfSymbolName: String {
        guard let level else { return "battery.0" }
        if isCharging { return "battery.100.bolt" }
        switch level {
        case 85...100: return "battery.100"
        case 60..<85: return "battery.75"
        case 35..<60: return "battery.50"
        case 15..<35: return "battery.25"
        default: return "battery.0"
        }
    }

    var statusDescription: String {
        guard let level else { return "Unavailable" }
        if isCharging {
            let source = plugged == "none" ? "" : " (\(plugged.uppercased()))"
            return "\(level)% · Charging\(source)"
        }
        return "\(level)%"
    }

    func update(level: Int, charging: Bool, plugged: String) {
        let clamped = min(max(level, 0), 100)
        self.level = clamped
        self.isCharging = charging
        self.plugged = plugged
        self.lastUpdatedAt = Date()
    }

    func update(from json: [String: Any]) {
        guard let num = json["level"] as? NSNumber else { return }
        let pct = num.intValue
        let charging = (json["charging"] as? Bool) ?? ((json["charging"] as? NSNumber)?.boolValue ?? false)
        let plugged = (json["plugged"] as? String) ?? "none"
        update(level: pct, charging: charging, plugged: plugged)
    }

    func clear() {
        level = nil
        isCharging = false
        plugged = "none"
        lastUpdatedAt = nil
    }
}
