import ChatOSCore
import Combine
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class LanguagePreferencesStore {
    private static let interfaceKey = "ChatOS.interfaceLanguage"
    nonisolated static let contextKey = "ChatOS.internalContextLanguage"

    private let defaults: UserDefaults
    private let coordinator: LanguagePreferencesCoordinator
    private let interfaceChanges: CurrentValueSubject<ChatOSLanguage, Never>
    @ObservationIgnored private var owner: String?

    private(set) var interfaceLanguage: ChatOSLanguage
    private(set) var contextLanguage: ChatOSLanguage
    private(set) var state: LanguagePreferencesCoordinator.State = .idle

    // The companion process needs an initial snapshot and subsequent UI language changes.
    var interfacePublisher: AnyPublisher<ChatOSLanguage, Never> {
        interfaceChanges.eraseToAnyPublisher()
    }

    init(
        defaults: UserDefaults = .standard,
        coordinator: LanguagePreferencesCoordinator = LanguagePreferencesCoordinator()
    ) {
        self.defaults = defaults
        self.coordinator = coordinator
        let initial = ChatOSLanguage(normalizing: defaults.string(forKey: Self.interfaceKey))
        interfaceLanguage = initial
        contextLanguage = ChatOSLanguage(promptLanguage: defaults.string(forKey: Self.contextKey))
        interfaceChanges = CurrentValueSubject(initial)
    }

    @discardableResult
    func bind(owner: String) -> Task<Void, Never> {
        self.owner = owner
        return synchronize(owner: owner, edit: nil)
    }

    func stop() {
        coordinator.stop()
        owner = nil
        state = .idle
    }

    func selectInterfaceLanguage(_ language: ChatOSLanguage) {
        guard language != interfaceLanguage else { return }
        edit(.init(interfaceLanguage: language, internalContextLanguage: contextLanguage))
    }

    func selectContextLanguage(_ language: ChatOSLanguage) {
        guard language != contextLanguage else { return }
        edit(.init(interfaceLanguage: interfaceLanguage, internalContextLanguage: language))
    }

    private func edit(_ preferences: UserLanguagePreferences) {
        apply(preferences)
        if let owner {
            synchronize(owner: owner, edit: preferences)
        }
    }

    @discardableResult
    private func synchronize(owner: String, edit: UserLanguagePreferences?) -> Task<Void, Never> {
        coordinator.perform(owner: owner, edit: edit) { [weak self] state in
            guard let self, self.owner == owner else { return }
            if case .loaded(let preferences) = state {
                apply(preferences)
            }
            self.state = state
        }
    }

    private func apply(_ preferences: UserLanguagePreferences) {
        defaults.set(preferences.interfaceLanguage.rawValue, forKey: Self.interfaceKey)
        defaults.set(preferences.internalContextLanguage.rawValue, forKey: Self.contextKey)
        if contextLanguage != preferences.internalContextLanguage {
            contextLanguage = preferences.internalContextLanguage
        }
        if interfaceLanguage != preferences.interfaceLanguage {
            interfaceLanguage = preferences.interfaceLanguage
            interfaceChanges.send(interfaceLanguage)
        }
    }
}

extension EnvironmentValues {
    var chatLanguage: ChatOSLanguage {
        locale.language.languageCode == .english ? .english : .simplifiedChinese
    }
}

extension ChatOSLanguage {
    func localized(_ chinese: String, english: String) -> String {
        self == .english ? english : chinese
    }
}
