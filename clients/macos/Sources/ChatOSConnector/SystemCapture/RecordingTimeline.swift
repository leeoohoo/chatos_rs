import CoreMedia

public enum RecordingQuality: Sendable, Hashable {
    case compact, standard, high

    var maxSide: Int {
        switch self {
        case .compact: 1280
        case .standard: 2560
        case .high: 4096
        }
    }

    func bitRate(pixels: Int) -> Int {
        switch self {
        case .compact: min(4_000_000, max(800_000, pixels * 3))
        case .standard: min(28_000_000, max(5_000_000, pixels * 5))
        case .high: min(55_000_000, max(7_000_000, pixels * 8))
        }
    }
}

struct RecordingTimeline {
    private var pausedAt: CMTime?
    private var resumedAt = CMTime.zero
    private(set) var offset = CMTime.zero

    mutating func setPaused(_ paused: Bool, at time: CMTime) {
        if paused {
            if pausedAt == nil { pausedAt = time }
        } else if let start = pausedAt {
            offset = offset + (time - start)
            resumedAt = time
            pausedAt = nil
        }
    }

    func accepts(_ time: CMTime) -> Bool {
        pausedAt == nil && time.isNumeric && time >= resumedAt
    }
}
