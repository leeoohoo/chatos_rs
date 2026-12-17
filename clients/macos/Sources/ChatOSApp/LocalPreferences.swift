import Foundation
import Observation
import SwiftUI

/// Settings stored on this Mac, independent of the signed-in account.
@MainActor
@Observable
final class LocalPreferences {
    static let defaultFontSize = 14.0
    static let fontSizeRange = 12.0...18.0
    private static let fontKey = "ChatOS.interfaceFontSize"
    private static let sleepKey = "ChatOS.preventsIdleSystemSleep"

    private let defaults: UserDefaults
    private let applySleepSetting: (Bool) -> Void
    private var fontSize: Double

    var preventsIdleSystemSleep: Bool {
        didSet {
            guard oldValue != preventsIdleSystemSleep else { return }
            defaults.set(preventsIdleSystemSleep, forKey: Self.sleepKey)
            applySleepSetting(preventsIdleSystemSleep)
        }
    }

    var interfaceFontSize: Double {
        get { fontSize }
        set {
            let normalized = Self.normalizedFontSize(newValue)
            guard normalized != fontSize else { return }
            fontSize = normalized
            defaults.set(normalized, forKey: Self.fontKey)
        }
    }

    convenience init() {
        let controller = AppIdleSleepController()
        self.init(defaults: .standard, applySleepSetting: controller.setEnabled)
    }

    init(defaults: UserDefaults, applySleepSetting: @escaping (Bool) -> Void) {
        self.defaults = defaults
        self.applySleepSetting = applySleepSetting
        let stored = defaults.object(forKey: Self.fontKey) as? Double
        fontSize = Self.normalizedFontSize(stored ?? Self.defaultFontSize)
        preventsIdleSystemSleep = defaults.bool(forKey: Self.sleepKey)
        if let stored, stored != fontSize {
            defaults.set(fontSize, forKey: Self.fontKey)
        }
        applySleepSetting(preventsIdleSystemSleep)
    }

    private static func normalizedFontSize(_ value: Double) -> Double {
        guard value.isFinite else { return defaultFontSize }
        return min(fontSizeRange.upperBound, max(fontSizeRange.lowerBound, value))
    }

    var interfaceFontScale: CGFloat {
        CGFloat(interfaceFontSize / Self.defaultFontSize)
    }

    var interfaceDynamicTypeSize: DynamicTypeSize {
        switch Int(interfaceFontSize.rounded()) {
        case ...12: .small
        case 13: .medium
        case 14: .large
        case 15: .xLarge
        case 16: .xxLarge
        case 17: .xxxLarge
        default: .accessibility1
        }
    }
}
