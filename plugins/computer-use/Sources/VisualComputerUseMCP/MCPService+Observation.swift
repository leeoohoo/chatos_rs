import Foundation
import MCP

extension MCPService {
    // The gap includes transport, client scheduling and decisions outside this worker.
    // Attach only durations, never arguments, window titles or screenshot contents.
    static func timedResult(
        _ result: CallTool.Result,
        previousEnd: ContinuousClock.Instant?,
        start: ContinuousClock.Instant,
        end: ContinuousClock.Instant
    ) -> CallTool.Result {
        func milliseconds(_ duration: Duration) -> Value {
            let parts = duration.components
            return .int(Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000))
        }
        var timing = ["processingMS": milliseconds(start.duration(to: end))]
        if let previousEnd {
            timing["previousCallGapMS"] = milliseconds(previousEnd.duration(to: start))
        }
        var timed = result
        var metadata = result._meta ?? Metadata()
        metadata.fields["chatos/timing"] = .object(timing)
        timed._meta = metadata
        return timed
    }

    static func observationResult(
        _ observation: ComputerController.CapturedObservation
    ) throws -> CallTool.Result {
        guard observation.beforeNavigation == nil, !observation.imageData.isEmpty else {
            throw VisualComputerUseError.invalidEncodedImage
        }
        return CallTool.Result(
            content: [
                .text(text: observation.metadata.modelSummary, annotations: nil, _meta: nil),
                .image(
                    data: observation.imageData.base64EncodedString(),
                    mimeType: observation.mimeType,
                    annotations: nil,
                    _meta: nil
                )
            ],
            structuredContent: Optional.some(try Value(observation.metadata)),
            isError: false
        )
    }
}

extension ObservationDTO {
    // ChatOS can project only the first text block and the image into model input.
    // Keep the decision-critical fields there, including unknown sharing status.
    var modelSummary: String {
        func number(_ value: Double) -> String {
            Int(exactly: value).map(String.init) ?? String(value)
        }
        func point(_ p: PointDTO) -> String {
            "(\(number(p.x)),\(number(p.y)))"
        }
        func rect(_ r: RectDTO) -> String {
            "(\(number(r.x)),\(number(r.y)),\(number(r.width)),\(number(r.height)))"
        }
        let app = activeApplication
        let unknown = "unknown"
        var lines = [String]()
        if app.windowSharingDisabled == true {
            lines.append("The foreground window disables sharing. Do not act on pixels behind it.")
        }
        if let response = visualResponse {
            lines.append("visualResponse.state=\(response.state.rawValue) \(response.guidance)")
        }
        lines.append("observationID: \(observationID)")
        if let count = navigationClicksPosted {
            lines.append("navigationClicksPosted=\(count). Verify the final destination in this image. Do not replay the sequence.")
        }
        if frameCounts.liveWhileWaiting {
            lines.append("Local capture active for this crop (30s idle limit). Each result still uses a fresh frame.")
        }
        if let visualSteps { lines.append(visualSteps.guidance) }
        if visualStepsReady == true {
            lines.append("visualStepsReady=true (run_visual_steps for a known reversible menu path or scrolling to an exact line)")
        }
        if filePickerPathReady == true {
            lines.append("filePickerPathReady=true. If Go to Folder contains only /, use enter_file_path with a full absolute path. Never send it via type_text.")
        }
        if navigationLabelReady == true {
            lines.append("navigationLabelReady=true (visible supported tabs or sidebar links only)")
        }
        if let navigationTargets, !navigationTargets.isEmpty {
            lines.append("navigationTargets=\(navigationTargets.map(point).joined(separator: " ")) " +
                "Verify the intended destination in this image. Reversible navigation only.")
        }
        lines.append("activeApplication=\(app.name ?? unknown) (\(app.bundleIdentifier ?? unknown)) " +
            "pid=\(app.processIdentifier.map(String.init) ?? unknown) windowID=\(app.windowID.map(String.init) ?? unknown) " +
            "windowSharingDisabled=\(app.windowSharingDisabled.map(String.init) ?? unknown)")
        lines.append("Global (x,y,width,height) window=\(app.windowFrame.map(rect) ?? unknown) " +
            "captureRegionGlobal=\(rect(captureRegionGlobal)) display=\(selectedDisplay.id) " +
            "displays=\(displays.map { "\($0.id)=\(rect($0.frame))" }.joined(separator: " ")) " +
            "desktop=\(rect(globalDesktopBounds))")
        lines.append("Image \(screenshotPixelWidth)x\(screenshotPixelHeight) " +
            "points/pixel=\(number(globalPointsPerScreenshotPixelX)),\(number(globalPointsPerScreenshotPixelY)) " +
            "virtualCursorGlobal=\(point(virtualCursorGlobal)) " +
            "cursorScreenshotPixel=\(cursorScreenshotPixel.map(point) ?? "outside capture") \(cursorVisualization)")
        return lines.joined(separator: "\n")
    }
}

extension MCPService {
    static func jsonResult<T: Codable>(_ value: T) throws -> CallTool.Result {
        CallTool.Result(
            content: [.text(text: try jsonString(value), annotations: nil, _meta: nil)],
            structuredContent: Optional.some(try Value(value)),
            isError: false
        )
    }

    static func failure(_ error: Error) -> CallTool.Result {
        .init(
            content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)],
            isError: true
        )
    }

    private static func jsonString<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
