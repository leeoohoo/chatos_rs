import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

@Test func timingSeparatesPluginProcessingFromTimeBetweenCalls() throws {
    let start = ContinuousClock.now
    let result = CallTool.Result(
        content: [], structuredContent: .object(["id": 3]), isError: false,
        _meta: Metadata(additionalFields: ["other": true])
    )
    let timed = MCPService.timedResult(
        result, previousEnd: start - .milliseconds(15_300), start: start, end: start + .milliseconds(145)
    )
    #expect(timed.structuredContent == result.structuredContent)
    #expect(timed._meta?["other"] == true)
    #expect(timed._meta?["chatos/timing"] == .object(["processingMS": 145, "previousCallGapMS": 15_300]))
}

@Test func firstCallHasNoGapAndRejectedInputGetsTimingWithoutArgumentData() async throws {
    let service = MCPService()
    // A stale ID stops input before any desktop access.
    let args: [String: Value] = ["observation_id": "stale", "text": "never-post-this"]
    let first = await service.call(name: "type_text", arguments: args)
    #expect(first.isError == true)
    let timing = try #require(first._meta?["chatos/timing"]?.objectValue)
    #expect(timing.count == 1)
    #expect(timing["processingMS"]?.intValue != nil)
    try await Task.sleep(for: .milliseconds(15))
    let next = await service.call(name: "type_text", arguments: args)
    let fields = try #require(next._meta?["chatos/timing"]?.objectValue)
    #expect(fields.count == 2)
    #expect(try #require(fields["previousCallGapMS"]?.intValue) >= 15)
    let json = try JSONEncoder().encode(next)
    #expect(!String(decoding: json, as: UTF8.self).contains("never-post-this"))
}

private func observation(sharing: Bool?, response: VisualResponse.State?, cursorPixel: PointDTO?) -> ObservationDTO {
    let frame = RectDTO(x: -1280, y: 0, width: 1280, height: 800)
    let screen = DisplayDTO(id: 9, isMain: false, frame: frame, nativePixelWidth: 2560,
                            nativePixelHeight: 1600, nativePixelsPerPointX: 2, nativePixelsPerPointY: 2)
    let app = ActiveApplicationDTO(
        name: "Editor", bundleIdentifier: "example.editor", processIdentifier: 42, windowID: 7,
        windowFrame: frame, windowSharingDisabled: sharing, windowTitle: "PRIVATE TITLE"
    )
    return ObservationDTO(
        observationID: "current-id", coordinateSystem: "global", activeApplication: app,
        globalDesktopBounds: frame, selectedDisplay: screen, displays: [screen],
        captureRegionGlobal: .init(x: -900, y: 0, width: 400, height: 300),
        virtualCursorGlobal: .init(x: cursorPixel == nil ? -200 : -700, y: 100),
        cursorScreenshotPixel: cursorPixel, virtualCursorIsInCaptureRegion: cursorPixel != nil,
        cursorVisualization: cursorPixel == nil ? "offscreen-edge-indicator" : "ai-orbit-reticle-with-cyan-hotspot",
        screenshotPixelWidth: 800, screenshotPixelHeight: 600, globalPointsPerScreenshotPixelX: 0.5,
        globalPointsPerScreenshotPixelY: 0.5, imageFormat: "png", encodedByteCount: 1,
        cursorMarkerIncluded: true, capturedAt: "", frameCounts: .init(snapshots: 1),
        visualResponse: response.map { VisualResponse(state: $0, samples: 3, elapsedMS: 250) }
    )
}

@Test func firstTextBlockIncludesWindowStateAndGeometryWithoutTitle() throws {
    let metadata = observation(sharing: false, response: .changedStable, cursorPixel: .init(x: 400, y: 200))
    let desktop = ObservedDesktop(app: metadata.activeApplication, displays: metadata.displays,
                                  revision: .init(session: 1, input: 1, pointer: 1))
    let result = try MCPService.observationResult(
        .init(metadata: metadata, desktop: desktop, imageData: Data([1]), mimeType: "image/png")
    )
    guard case .text(let summary, _, _) = result.content.first,
          case .image(let data, _, _, _) = result.content.last else {
        Issue.record("The MCP projection requires a first text block and the image")
        return
    }
    #expect(data == "AQ==")
    #expect(result.structuredContent == (try Value(metadata)))
    for field in ["current-id", "pid=42", "windowID=7", "windowSharingDisabled=false",
                  "(-1280,0,1280,800)", "(-900,0,400,300)", "800x600", "0.5,0.5",
                  "(-700,100)", "(400,200)", "changed_stable"] {
        #expect(summary.contains(field))
    }
    #expect(!summary.contains("PRIVATE TITLE"))
}

@Test func summariesKeepAllRecoveryGuidanceAndUnknownWindowStatus() {
    let states: [VisualResponse.State] = [
        .changedStable, .observedStable, .textVisible, .textEcho, .textPending, .textUnavailable,
        .unchanged, .unstable
    ]
    for state in states {
        let dto = observation(sharing: true, response: state, cursorPixel: nil)
        let summary = dto.modelSummary
        #expect(summary.contains("Do not act on pixels behind it"))
        #expect(summary.contains("visualResponse.state=" + state.rawValue))
        #expect(summary.contains(dto.visualResponse!.guidance))
        #expect(summary.contains("outside capture"))
    }
    let plain = observation(sharing: nil, response: nil, cursorPixel: nil).modelSummary
    #expect(plain.contains("windowSharingDisabled=unknown"))
    #expect(!plain.contains("visualResponse.state"))
}
