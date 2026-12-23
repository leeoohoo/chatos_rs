import CoreGraphics
import Foundation
import MCP

/// Coordinates select a previously offered target. A label has no caller-supplied
/// coordinates and must be located visually in the verified window.
enum NavigationClick: Sendable, Equatable {
    case remember
    case revisit(PointDTO)
    case label(String, observationID: String, next: String? = nil)

    static func parse(_ arguments: [String: Value]) throws -> Self? {
        let remember = arguments["remember_navigation"] ?? false
        let requested = arguments["navigation_target"]
        let label = arguments["navigation_label"]
        let follow = arguments["navigation_next"]
        guard follow == nil || label != nil else {
            throw VisualComputerUseError.invalidArgument("navigation_next requires navigation_label.")
        }
        guard remember != false || requested != nil || label != nil else { return nil }
        guard let id = arguments["observation_id"]?.stringValue, !id.isEmpty,
              (arguments["button"] ?? "left") == "left", (arguments["count"] ?? 1) == 1,
              arguments["wait_for_text"] == nil,
              arguments["settle_ms"] == nil || (arguments["settle_ms"]?.intValue ?? -1) >= 250 else {
            throw VisualComputerUseError.invalidArgument(
                "Navigation requires the latest observation_id, a single left click, no receipt and at least 250 ms settling."
            )
        }
        if let label {
            guard remember == false, requested == nil,
                  arguments["x"] == nil, arguments["y"] == nil, arguments["capture_after"] == nil,
                  let text = label.stringValue, LabelNavigation.labels.contains(text) else {
                throw VisualComputerUseError.invalidArgument(
                    "Choose one supported navigation_label without other navigation options. Use move_mouse for ordinary clicks."
                )
            }
            if let follow {
                guard let next = follow.stringValue, LabelNavigation.labels.contains(next), next != text,
                      next.utf8.allSatisfy({ $0 < 128 }) == text.utf8.allSatisfy({ $0 < 128 }) else {
                    throw VisualComputerUseError.invalidArgument(
                        "navigation_next requires one distinct supported label in the same language."
                    )
                }
                return .label(text, observationID: id, next: next)
            }
            return .label(text, observationID: id)
        }
        if remember == true, requested == nil { return .remember }
        func coordinate(_ field: Value?) -> Double? {
            field?.doubleValue ?? field?.intValue.map(Double.init)
        }
        guard remember == false, let point = requested?.objectValue, point.count == 2,
              let x = coordinate(point["x"]), let y = coordinate(point["y"]), x.isFinite, y.isFinite else {
            throw VisualComputerUseError.invalidArgument("Choose remember_navigation or one offered navigation_target.")
        }
        return .revisit(.init(x: x, y: y))
    }
}

/// A wider context prevents a blank part of one list row from authorizing a
/// different row. Only a process-local digest of the surrounding RGB is kept.
struct NavigationSignature: Sendable, Equatable {
    let region: RectDTO
    let width: Int
    let height: Int
    private let digest: Int

    init?(frame: CGImage, region: RectDTO, cursor: PointDTO) {
        let box = RectDTO(x: cursor.x - 112, y: cursor.y - 20, width: 224, height: 40)
        guard ComputerController.contains(region, box) else { return nil }
        let sx = Double(frame.width) / region.width
        let sy = Double(frame.height) / region.height
        let pixels = CGRect(
            x: (box.x - region.x) * sx, y: (box.y - region.y) * sy,
            width: box.width * sx, height: box.height * sy
        ).integral
        guard pixels.width >= 112, pixels.height >= 20,
              let patch = frame.cropping(to: pixels),
              let sample = try? ScreenSample(patch, maxSide: 224) else { return nil }
        var hash = Hasher()
        var low = UInt8.max
        var high = UInt8.min
        // The fourth byte is unused by the bitmap context.
        for i in stride(from: 0, to: sample.pixels.count, by: 4) {
            let r = sample.pixels[i], g = sample.pixels[i + 1], b = sample.pixels[i + 2]
            let gray = UInt8((Int(r) + Int(g) + Int(b)) / 3)
            low = min(low, gray)
            high = max(high, gray)
            hash.combine(r)
            hash.combine(g)
            hash.combine(b)
        }
        guard high - low >= 40 else { return nil }
        self.region = region
        width = frame.width
        height = frame.height
        digest = hash.finalize()
    }
}

extension ClickTarget {
    func matchesNavigation(_ current: Self) -> Bool {
        signature != nil && signature == current.signature && matches(current)
    }
}

struct NavigationHistory {
    private struct Entry {
        let target: ClickTarget
        let registered: ContinuousClock.Instant
    }

    private var entries: [Entry] = []
    private var offered: [PointDTO] = []
    private var desktop: ObservedDesktop?

    mutating func clearOffers() { offered.removeAll() }

    mutating func take(_ point: PointDTO, now: ContinuousClock.Instant = .now) throws -> ClickTarget {
        defer { clearOffers() }
        guard offered.contains(point),
              let entry = entries.first(where: { $0.target.cursor == point }),
              entry.registered.duration(to: now) < .seconds(120) else {
            throw VisualComputerUseError.invalidArgument(
                "Navigation target unavailable. No click sent. Observe again and verify with move_mouse."
            )
        }
        return entry.target
    }

    /// Only a settled navigation result can advertise the next choices.
    /// Rechecking an old entry never extends its lifetime.
    mutating func finish(
        mode: NavigationClick, target: ClickTarget, original: ObservedDesktop, current: ObservedDesktop,
        response: VisualResponse.State?, frame: CGImage, region: RectDTO, display: DisplayDTO,
        now: ContinuousClock.Instant = .now
    ) -> [PointDTO]? {
        guard response == .changedStable, original.sameDestination(as: current),
              current.window != nil, current.sharingDisabled == false, let window = current.frame,
              target.processID == current.pid, target.display == display,
              ComputerController.contains(window, target.cursor) else {
            self = .init()
            return nil
        }
        if desktop?.sameDestination(as: current) != true { self = .init() }
        desktop = current
        entries.removeAll { $0.registered.duration(to: now) >= .seconds(120) }
        if mode == .remember, target.signature != nil {
            entries.removeAll { $0.target.cursor == target.cursor }
            entries.append(Entry(target: target, registered: now))
            if entries.count > 8 { entries.removeFirst() }
        }
        offered = entries.compactMap { entry in
            let point = entry.target.cursor
            // The reticle must not cover the next verification area.
            guard abs(point.x - target.cursor.x) > 144 || abs(point.y - target.cursor.y) > 52,
                  let candidate = try? ClickTarget(
                    frame: frame, region: region, display: display, cursor: point, processID: current.pid
                  ), entry.target.matchesNavigation(candidate) else { return nil }
            return point
        }
        return offered.isEmpty ? nil : offered
    }
}
