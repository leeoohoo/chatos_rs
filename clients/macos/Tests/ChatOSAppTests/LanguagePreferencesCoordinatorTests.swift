import ChatOSCore
import Testing
@testable import ChatOSApp

@MainActor
struct LanguagePreferencesCoordinatorTests {
    @Test func lateFetchCannotOverwriteAnEdit() async {
        let service = SuspendedPreferences()
        let coordinator = LanguagePreferencesCoordinator(service: service)
        var states: [LanguagePreferencesCoordinator.State] = []
        let load = coordinator.perform(owner: "first", edit: nil) { states.append($0) }
        await service.waitForLoad()
        let edit = UserLanguagePreferences(interfaceLanguage: .english, internalContextLanguage: .english)
        let save = coordinator.perform(owner: "first", edit: edit) { states.append($0) }
        await service.finishLoad()
        await load.value
        await save.value
        #expect(states == [.loading, .debouncing, .saving, .loaded(edit)])
    }

    @Test func stopInvalidatesInFlightAccountLoad() async {
        let service = SuspendedPreferences()
        let coordinator = LanguagePreferencesCoordinator(service: service)
        var states: [LanguagePreferencesCoordinator.State] = []
        let load = coordinator.perform(owner: "first", edit: nil) { states.append($0) }
        await service.waitForLoad()
        coordinator.stop()
        await service.finishLoad()
        await load.value
        #expect(states == [.loading])
    }
}

private actor SuspendedPreferences: UserLanguagePreferencesServicing {
    private var fetchContinuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func waitForLoad() async {
        if fetchContinuation == nil {
            await withCheckedContinuation { waiter = $0 }
        }
    }

    func finishLoad() {
        fetchContinuation?.resume()
        fetchContinuation = nil
    }

    func fetch(userID: String) async throws -> UserLanguagePreferences {
        await withCheckedContinuation { continuation in
            fetchContinuation = continuation
            waiter?.resume()
            waiter = nil
        }
        return .init(interfaceLanguage: .simplifiedChinese, internalContextLanguage: .simplifiedChinese)
    }

    func update(userID: String, preferences: UserLanguagePreferences) async throws -> UserLanguagePreferences {
        preferences
    }
}
