@preconcurrency import ScreenCaptureKit
import Foundation
import os
import VideoToolbox

/// Both timestamps use mach_absolute_time. A callback that started before
/// dispatch can still report a later display time, or finish much later.
struct FrameSlot<Buffer> {
    private var buffer: Buffer?
    private var displayTime: UInt64 = 0
    private var callbackTime: UInt64 = 0
    private(set) var closed = false

    mutating func offer(_ value: Buffer, displayed: UInt64, callback: UInt64) {
        guard !closed, displayed > displayTime, callback > callbackTime else { return }
        buffer = value
        displayTime = displayed
        callbackTime = callback
    }

    mutating func take(after boundary: UInt64) -> Buffer? {
        defer { buffer = nil }
        guard displayTime > boundary, callbackTime > boundary else { return nil }
        return buffer
    }

    mutating func close() {
        buffer = nil
        closed = true
    }
}

struct FrameCounts: Codable, Sendable, Equatable {
    var streamed = 0
    var snapshots = 0
    var streamAttempted = false
    var streamReused = false
    var liveWhileWaiting = false
}

/// When the screen is quiet, repeated start/stop cycles can flash the system
/// recording indicator without contributing a single usable frame. Keep doing
/// all the same fresh samples, using snapshots until the next bounded probe.
struct StreamPolicy {
    private var display: DisplayDTO?
    private var region: RectDTO?
    private var misses = 0
    private var retryAt: ContinuousClock.Instant?

    mutating func shouldTry(
        display: DisplayDTO, region: RectDTO, now: ContinuousClock.Instant = .now
    ) -> Bool {
        if self.display != display || self.region != region {
            self = Self()
            self.display = display
            self.region = region
        }
        return retryAt.map { now >= $0 } ?? true
    }

    mutating func record(_ frames: FrameCounts, now: ContinuousClock.Instant = .now) {
        guard frames.streamAttempted else { return }
        if frames.streamed > 0 {
            misses = 0
            retryAt = nil
        } else {
            misses = min(2, misses + 1)
            if misses == 2 { retryAt = now + .seconds(15) }
        }
    }
}

/// One immutable capture configuration. A lease may span multiple observations,
/// but each image still needs its own post-request time boundary.
@available(macOS 14.0, *)
final class LiveCapture: NSObject, SCStreamOutput, SCStreamDelegate, IdleStream, @unchecked Sendable {
    private struct State {
        var slot = FrameSlot<CVPixelBuffer>()
        var lastComplete: ContinuousClock.Instant?
        var flowing = false
        var started = false
    }

    // The retained CVPixelBuffer is read-only. Ownership passes from the
    // serial callback to a single consumer by removing it under this lock.
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let width: Int
    private let height: Int
    private var stream: SCStream?

    init(filter: SCContentFilter, configuration: SCStreamConfiguration) throws {
        width = configuration.width
        height = configuration.height
        super.init()
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(
            self, type: .screen,
            sampleHandlerQueue: DispatchQueue(label: "computer-use.frames", qos: .userInitiated)
        )
        self.stream = stream
        // Overlap cold start with the regular baseline screenshot.
        stream.startCapture { [weak self, stream] error in
            if error != nil {
                self?.state.withLockUnchecked { $0.slot.close() }
                return
            }
            let closed = self?.state.withLockUnchecked {
                $0.started = true
                return $0.slot.closed
            } ?? true
            if closed { stream.stopCapture(completionHandler: nil) }
        }
    }

    var usable: Bool { state.withLockUnchecked { !$0.slot.closed } }

    func close() {
        let stop = state.withLockUnchecked {
            $0.slot.close()
            return $0.started
        }
        if stop { stream?.stopCapture(completionHandler: nil) }
        stream = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        state.withLockUnchecked { $0.slot.close() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let callback = mach_absolute_time()
        guard type == .screen, sample.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(
                sample, createIfNecessary: false
              ) as? [[SCStreamFrameInfo: Any]])?.first,
              (info[.status] as? NSNumber)?.intValue == SCFrameStatus.complete.rawValue,
              let displayTime = (info[.displayTime] as? NSNumber)?.uint64Value,
              let buffer = sample.imageBuffer,
              CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height else { return }
        state.withLockUnchecked {
            $0.slot.offer(buffer, displayed: displayTime, callback: callback)
            $0.flowing = $0.lastComplete.map { $0.duration(to: .now) < .milliseconds(40) } == true
            $0.lastComplete = .now
        }
    }

    /// Never serve an old frame from the cache. On an idle display the system
    /// may send no complete frames at all, so immediately fall back to a grab.
    func nextImage() async throws -> CGImage? {
        let boundary = mach_absolute_time()
        let start = ContinuousClock.now
        let active = state.withLockUnchecked {
            !$0.slot.closed && $0.flowing && $0.lastComplete.map { $0.duration(to: start) < .milliseconds(40) } == true
        }
        guard active else { return nil }
        while start.duration(to: .now) < .milliseconds(25) {
            try Task.checkCancellation()
            if let buffer = state.withLockUnchecked({ $0.slot.take(after: boundary) }) {
                var image: CGImage?
                guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr
                    else { return nil }
                return image
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        return nil
    }
}
