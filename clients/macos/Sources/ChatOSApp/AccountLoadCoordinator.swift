import ChatOSCore

/// Keep the resource-specific request tokens distinct while sharing the
/// cancellation and completion rules for account-bound loads.
protocol AccountLoadState {
    associatedtype Token
    mutating func begin(ownerUserID: String, accountGeneration: UInt64) -> Token
    func accepts(_ token: Token, ownerUserID: String?, accountGeneration: UInt64) -> Bool
    mutating func finish(_ token: Token) -> Bool
    mutating func reset()
}

extension WorkspaceLoadState: AccountLoadState {}
extension RemoteConnectionsLoadState: AccountLoadState {}
extension PluginApplicationsLoadState: AccountLoadState {}

@MainActor
final class AccountLoadCoordinator<State: AccountLoadState> {
    private var state: State
    private var task: Task<Void, Never>?

    init(_ state: State) { self.state = state }

    func stop() {
        state.reset()
        task?.cancel()
        task = nil
    }

    func accepts(_ token: State.Token, ownerUserID: String?, accountGeneration: UInt64) -> Bool {
        state.accepts(token, ownerUserID: ownerUserID, accountGeneration: accountGeneration)
    }

    @discardableResult
    func load<Output>(
        ownerUserID: String,
        accountGeneration: UInt64,
        operation: @escaping @MainActor (State.Token) async throws -> Output,
        completion: @escaping @MainActor (Result<Output, Error>) -> Void
    ) -> Task<Void, Never> {
        stop()
        let token = state.begin(ownerUserID: ownerUserID, accountGeneration: accountGeneration)
        let work = Task { [weak self] in
            let result: Result<Output, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await operation(token))
            } catch {
                result = .failure(error)
            }
            // Only the current request may clear the spinner or publish results.
            guard let self, state.finish(token) else { return }
            task = nil
            completion(result)
        }
        task = work
        return work
    }
}
