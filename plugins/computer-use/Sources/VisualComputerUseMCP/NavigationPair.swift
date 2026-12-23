@preconcurrency import CoreGraphics
import Foundation

/// Exactly two verified reversible navigations within one MCP tool call.
/// Never expose the intermediate ID outside the worker or accept arbitrary keys.
enum NavigationPair {
    typealias Result = ComputerController.CapturedObservation
    typealias Step = (mode: NavigationClick, desktop: ObservedDesktop)

    static func requireNewHotspot(
        _ target: ClickTarget, in frame: CGImage, previous: CGImage, region: RectDTO
    ) throws {
        guard frame.width == previous.width, frame.height == previous.height else { throw LabelNavigation.unavailable }
        let old = try ClickTarget(frame: previous, region: region, display: target.display,
                                  cursor: target.cursor, processID: target.processID)
        guard !old.matches(target) else { throw LabelNavigation.unavailable }
    }

    static func finish(
        first: Result, original: ObservedDesktop, next: String,
        isolation: isolated (any Actor)? = #isolation,
        perform: (Step, CGImage) async throws -> Result
    ) async throws -> Result {
        let desktop = first.desktop
        guard first.metadata.visualResponse?.state == .changedStable,
              first.metadata.navigationLabelReady == true,
              !first.metadata.observationID.isEmpty,
              desktop.sameDestination(as: original), desktop.sharingDisabled == false,
              (desktop.window ?? 0) > 0, (desktop.pid ?? 0) > 0, desktop.frame != nil,
              desktop.revision.followsSingleClick(from: original.revision),
              let before = first.beforeNavigation else {
            throw VisualComputerUseError.invalidArgument(
                "First click posted. Second click blocked by an unverified transition. Do not repeat. Call observe_screen."
            )
        }
        let step = NavigationClick.label(next, observationID: first.metadata.observationID)
        do {
            try Task.checkCancellation()
            var result = try await perform((step, desktop), before)
            // Count all sampling within the tool call. Only the final image
            // determines whether a stream is still active after the call.
            let prior = first.metadata.frameCounts
            var counts = result.metadata.frameCounts
            counts.streamed += prior.streamed
            counts.snapshots += prior.snapshots
            counts.streamAttempted = counts.streamAttempted || prior.streamAttempted
            counts.streamReused = counts.streamReused || prior.streamReused
            result.metadata.frameCounts = counts
            result.metadata.navigationClicksPosted = 2
            return result
        } catch let error as DisplayUnavailable {
            throw error
        } catch {
            throw VisualComputerUseError.invalidArgument(
                "Navigation interrupted after the first click. The second click is unconfirmed. Do not replay either click. Call observe_screen."
            )
        }
    }
}
