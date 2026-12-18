import ChatOSCore
import Combine
import SwiftUI
import XCTest
@testable import ChatOSApp

@MainActor
final class LanguagePreferencesStoreTests: XCTestCase {
    func testContextEditsDoNotRepublishTheInterfaceLanguage() throws {
        let suite = "LanguagePreferencesStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("en-US", forKey: "ChatOS.interfaceLanguage")
        let store = LanguagePreferencesStore(defaults: defaults)
        var languages: [ChatOSLanguage] = []
        let subscription = store.interfacePublisher.sink { languages.append($0) }
        defer { subscription.cancel() }

        store.selectContextLanguage(.english)
        XCTAssertEqual(languages, [.english])
        store.selectInterfaceLanguage(.simplifiedChinese)
        store.selectInterfaceLanguage(.simplifiedChinese)
        XCTAssertEqual(languages, [.english, .simplifiedChinese])
        XCTAssertEqual(defaults.string(forKey: "ChatOS.internalContextLanguage"), "en-US")
        XCTAssertEqual(defaults.string(forKey: "ChatOS.interfaceLanguage"), "zh-CN")
        XCTAssertEqual(store.state, .idle)
    }

    func testSwitchingAccountCancelsPendingEditAndRestoresBothLanguages() async throws {
        let suite = "LanguagePreferencesStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = Self.makeService(suite: suite)
        let second = UserLanguagePreferences(interfaceLanguage: .simplifiedChinese, internalContextLanguage: .english)
        _ = try await service.update(userID: "second", preferences: second)
        let store = LanguagePreferencesStore(
            defaults: defaults,
            coordinator: LanguagePreferencesCoordinator(service: service)
        )
        await store.bind(owner: "first").value
        store.selectInterfaceLanguage(.english)
        XCTAssertEqual(store.state, .debouncing)
        await store.bind(owner: "second").value
        XCTAssertEqual(store.state, .loaded(second))
        XCTAssertEqual(store.interfaceLanguage, .simplifiedChinese)
        XCTAssertEqual(store.contextLanguage, .english)
        XCTAssertEqual(defaults.string(forKey: "ChatOS.interfaceLanguage"), "zh-CN")
        XCTAssertEqual(defaults.string(forKey: "ChatOS.internalContextLanguage"), "en-US")
        store.stop()
        store.selectContextLanguage(.simplifiedChinese)
        XCTAssertEqual(store.state, .idle)
        let saved = try await service.fetch(userID: "second")
        XCTAssertEqual(saved, second)
    }

    private nonisolated static func makeService(suite: String) -> LocalUserLanguagePreferencesService {
        LocalUserLanguagePreferencesService(userDefaults: UserDefaults(suiteName: suite)!)
    }

    func testChatViewsFollowBothSupportedLocales() {
        var values = EnvironmentValues()
        for language in ChatOSLanguage.allCases {
            values.locale = language.locale
            XCTAssertEqual(values.chatLanguage, language)
            XCTAssertEqual(values.chatLanguage.localized("任务", english: "Task"),
                           language == .english ? "Task" : "任务")
        }
    }
}
