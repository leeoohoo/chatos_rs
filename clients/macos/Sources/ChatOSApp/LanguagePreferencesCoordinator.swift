import ChatOSCore
import Foundation

/// Only the latest load or edit can update the UI. In particular, a delayed
/// initial fetch cannot overwrite a newer choice made while signing in.
@MainActor
final class LanguagePreferencesCoordinator {
    enum State: Equatable {
        case idle, loading, debouncing, saving
        case loaded(UserLanguagePreferences)
        case failed(String)
    }

    private let service: any UserLanguagePreferencesServicing
    private var task: Task<Void, Never>?

    init(service: any UserLanguagePreferencesServicing = LocalUserLanguagePreferencesService()) {
        self.service = service
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    @discardableResult
    func perform(
        owner: String, edit: UserLanguagePreferences?,
        publish: @escaping @MainActor (State) -> Void
    ) -> Task<Void, Never> {
        stop()
        publish(edit == nil ? .loading : .debouncing)
        let operation = Task { [service] in
            do {
                try Task.checkCancellation()
                let result: UserLanguagePreferences
                if let edit {
                    try await Task.sleep(for: .milliseconds(250))
                    try Task.checkCancellation()
                    publish(.saving)
                    result = try await service.update(userID: owner, preferences: edit)
                } else {
                    result = try await service.fetch(userID: owner)
                }
                try Task.checkCancellation()
                publish(.loaded(result))
            } catch {
                guard !Task.isCancelled else { return }
                publish(error is CancellationError ? .idle : .failed(error.localizedDescription))
            }
        }
        task = operation
        return operation
    }
}
