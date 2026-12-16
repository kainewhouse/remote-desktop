import Foundation
import RDKit

enum ScreenSharingColor: String, CaseIterable, Identifiable {
    case automatic, reduced, full

    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .reduced: return "Reduced (16-bit)"
        case .full: return "Full (24-bit)"
        }
    }

    func format(remote: Bool) -> RFBPixelFormat {
        switch self {
        case .automatic: return remote ? .rgb565 : .fullColor
        case .reduced: return .rgb565
        case .full: return .fullColor
        }
    }
}

enum QualityPreset: String, CaseIterable, Identifiable {
    case low, balanced, high

    var id: String { rawValue }

    var title: String {
        switch self {
        case .low: return "Low"
        case .balanced: return "Balanced"
        case .high: return "High"
        }
    }

    var detail: String {
        switch self {
        case .low: return "1280 px · 30 fps · 2.5 Mbps"
        case .balanced: return "1920 px · 60 fps · 8 Mbps"
        case .high: return "Native · 60 fps · 20 Mbps"
        }
    }

    var config: StreamConfig {
        switch self {
        case .low: return .low
        case .balanced: return .balanced
        case .high: return .high
        }
    }
}

enum InputMode: String, CaseIterable, Identifiable {
    case trackpad, touch

    var id: String { rawValue }
    var title: String { self == .trackpad ? "Trackpad" : "Touch" }
    var symbol: String { self == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.point.up.left" }
}

/// Keys shared by `@AppStorage` (SwiftUI) and `AppSettings` (UIKit code).
enum SettingsKey {
    static let screenSharingColor = "screenSharingColor"
    static let quality = "quality"
    static let inputMode = "inputMode"
    static let naturalScrolling = "naturalScrolling"
    static let trackpadSpeed = "trackpadSpeed"
    static let showStats = "showStats"
}

enum AppSettings {
    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            SettingsKey.screenSharingColor: ScreenSharingColor.automatic.rawValue,
            SettingsKey.quality: QualityPreset.balanced.rawValue,
            SettingsKey.inputMode: InputMode.trackpad.rawValue,
            SettingsKey.naturalScrolling: true,
            SettingsKey.trackpadSpeed: 1.0,
            SettingsKey.showStats: false,
        ])
    }

    private static var d: UserDefaults { .standard }

    static var screenSharingColor: ScreenSharingColor {
        ScreenSharingColor(rawValue: d.string(forKey: SettingsKey.screenSharingColor) ?? "") ?? .automatic
    }

    static var quality: QualityPreset {
        get { QualityPreset(rawValue: d.string(forKey: SettingsKey.quality) ?? "") ?? .balanced }
        set { d.set(newValue.rawValue, forKey: SettingsKey.quality) }
    }

    static var inputMode: InputMode {
        get { InputMode(rawValue: d.string(forKey: SettingsKey.inputMode) ?? "") ?? .trackpad }
        set { d.set(newValue.rawValue, forKey: SettingsKey.inputMode) }
    }

    static var naturalScrolling: Bool { d.bool(forKey: SettingsKey.naturalScrolling) }

    static var trackpadSpeed: Double {
        let v = d.double(forKey: SettingsKey.trackpadSpeed)
        return v > 0 ? v : 1.0
    }

    static var showStats: Bool {
        get { d.bool(forKey: SettingsKey.showStats) }
        set { d.set(newValue, forKey: SettingsKey.showStats) }
    }
}
