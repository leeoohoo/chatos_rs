import Foundation

// A lease never changes display, dimensions, crop or excluded windows.
struct CaptureKey: Equatable, Sendable {
    let display: DisplayDTO
    let region: RectDTO
    let width: Int
    let height: Int
    let exclusions: [UInt32]
}

protocol IdleStream: AnyObject, Sendable {
    var usable: Bool { get }
    func close()
}

/// Own the stream only between tools. A checkout transfers ownership to the
/// current tool, so an old expiry task can never close a newly active stream.
actor IdleCapture {
    struct Checkout: Sendable {
        let stream: any IdleStream
        let view: ScreenSample
        let desktop: ObservedDesktop
    }

    private struct Held {
        let checkout: Checkout
        let key: CaptureKey
        let deadline: ContinuousClock.Instant
        let generation: UInt64
    }

    private var held: Held?
    private var timer: Task<Void, Never>?
    private var generation: UInt64 = 0
    private let revision: @Sendable () -> DesktopRevision

    init(revision: @escaping @Sendable () -> DesktopRevision = DesktopRevision.current) {
        self.revision = revision
    }

    deinit {
        timer?.cancel()
        held?.checkout.stream.close()
    }

    @discardableResult
    func stop() -> Bool {
        timer?.cancel()
        timer = nil
        guard let checkout = held?.checkout else { return false }
        held = nil
        checkout.stream.close()
        return true
    }

    func park(
        _ stream: any IdleStream, key: CaptureKey, desktop: ObservedDesktop, view: ScreenSample,
        continuing previous: ObservedDesktop? = nil, lifetime: Duration = .seconds(30)
    ) -> Bool {
        stop()
        guard stream.usable, !Task.isCancelled,
              previous?.sameDestination(as: desktop) != false,
              desktop.sharingDisabled == false, (desktop.pid ?? 0) > 0, (desktop.window ?? 0) > 0,
              desktop.displays.contains(key.display), desktop.revision == revision() else { return false }
        generation &+= 1
        let token = generation
        let deadline = ContinuousClock.now + min(lifetime, .seconds(30))
        held = Held(checkout: .init(stream: stream, view: view, desktop: desktop), key: key,
                    deadline: deadline, generation: token)
        timer = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(until: min(deadline, .now + .milliseconds(200)), clock: .continuous)
                    guard await self?.stillValid(token) == true else { return }
                }
            } catch { /* checked out or closed */ }
        }
        return true
    }

    private func stillValid(_ token: UInt64) -> Bool {
        guard let held, held.generation == token else { return false }
        guard held.checkout.stream.usable, .now < held.deadline, revision() == held.checkout.desktop.revision else {
            stop()
            return false
        }
        return true
    }

    func take(for key: CaptureKey) -> Checkout? {
        guard let held, held.key == key, stillValid(held.generation) else {
            stop()
            return nil
        }
        timer?.cancel()
        timer = nil
        self.held = nil
        return held.checkout
    }
}
