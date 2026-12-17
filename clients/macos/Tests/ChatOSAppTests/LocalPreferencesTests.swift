import SwiftUI
import XCTest
@testable import ChatOSApp

@MainActor
final class LocalPreferencesTests: XCTestCase {
    func testRestoresAndPersistsSettingsWithoutRepeatingSleepChanges() throws {
        let suite = "LocalPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "ChatOS.preventsIdleSystemSleep")
        defaults.set(16.0, forKey: "ChatOS.interfaceFontSize")
        var applied: [Bool] = []
        let preferences = LocalPreferences(defaults: defaults) { applied.append($0) }
        XCTAssertEqual(applied, [true])
        XCTAssertEqual(preferences.interfaceFontScale, 16.0 / 14.0)
        XCTAssertEqual(preferences.interfaceDynamicTypeSize, .xxLarge)
        preferences.preventsIdleSystemSleep = true
        preferences.interfaceFontSize = 17
        preferences.preventsIdleSystemSleep = false
        XCTAssertEqual(applied, [true, false])
        let restored = LocalPreferences(defaults: defaults) { applied.append($0) }
        XCTAssertFalse(restored.preventsIdleSystemSleep)
        XCTAssertEqual(restored.interfaceFontSize, 17)
        XCTAssertEqual(applied, [true, false, false])
    }

    func testRepairsInvalidStoredFontAndClampsChangesBeforePersistence() throws {
        let suite = "LocalPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "ChatOS.interfaceFontSize"
        for invalid in [Double.infinity, -Double.infinity, Double.nan] {
            defaults.set(invalid, forKey: key)
            let preferences = LocalPreferences(defaults: defaults) { _ in }
            XCTAssertEqual(preferences.interfaceDynamicTypeSize, .large)
            XCTAssertEqual(defaults.double(forKey: key), 14)
        }
        defaults.set(99.0, forKey: key)
        let preferences = LocalPreferences(defaults: defaults) { _ in }
        XCTAssertEqual(preferences.interfaceDynamicTypeSize, .accessibility1)
        XCTAssertEqual(defaults.double(forKey: key), 18)
        preferences.interfaceFontSize = 5
        XCTAssertEqual(preferences.interfaceDynamicTypeSize, .small)
        XCTAssertEqual(defaults.double(forKey: key), 12)
        preferences.interfaceFontSize = .nan
        XCTAssertEqual(preferences.interfaceFontScale, 1)
        XCTAssertEqual(defaults.double(forKey: key), 14)
    }
}
