import CoreGraphics
import Foundation

enum DisplayUnavailable: String, LocalizedError {
    case asleep, offline, inactive
    case enumerationFailed = "enumeration_failed"
    case captureNotReady = "capture_not_ready"

    var errorDescription: String? {
        let reason = switch self {
        case .asleep: "macOS reports a sleeping display. Wake the display and unlock the desktop if needed."
        case .offline: "macOS reports no online displays. Check the display connection and desktop session."
        case .inactive: "A display is connected but macOS has no drawable desktop. Check the screen and desktop session."
        case .enumerationFailed: "CoreGraphics could not enumerate displays. Check the desktop session."
        case .captureNotReady: "The display is active but ScreenCaptureKit has not made it available for capture."
        }
        return "\(reason) Call observe_screen to verify a fresh image before continuing. Do not repeat unconfirmed input."
    }
}

extension ComputerController {
    private static func displayIDs(
        _ list: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) throws -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard list(0, nil, &count) == .success else { throw DisplayUnavailable.enumerationFailed }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        let result = ids.withUnsafeMutableBufferPointer { buffer in
            list(UInt32(buffer.count), buffer.baseAddress, &count)
        }
        guard result == .success else { throw DisplayUnavailable.enumerationFailed }
        return Array(ids.prefix(Int(count)))
    }

    static func activeDisplays(
        active: () throws -> [CGDirectDisplayID] = { try displayIDs(CGGetActiveDisplayList) },
        online: () throws -> [CGDirectDisplayID] = { try displayIDs(CGGetOnlineDisplayList) },
        asleep: (CGDirectDisplayID) -> Bool = { CGDisplayIsAsleep($0) != 0 },
        describe: (CGDirectDisplayID) -> DisplayDTO = displayDTO
    ) throws -> [DisplayDTO] {
        var displays = [DisplayDTO]()
        for id in try active() where !asleep(id) {
            let display = describe(id)
            guard display.frame.width > 0, display.frame.height > 0,
                  display.nativePixelWidth > 0, display.nativePixelHeight > 0 else { continue }
            displays.append(display)
        }
        guard displays.isEmpty else { return displays }

        // Online displays include sleeping panels and non-drawable mirrors.
        // Use this list for diagnostics only, never to pick an input target.
        let connected = try online()
        guard !connected.isEmpty else { throw DisplayUnavailable.offline }
        throw connected.contains(where: asleep) ? DisplayUnavailable.asleep : DisplayUnavailable.inactive
    }
}
