@preconcurrency import CoreGraphics
import Foundation

enum WorkflowInput: Sendable {
    case field(TaskField)
    case click(PointDTO), scroll(PointDTO), scrollBy(PointDTO, Int32), slash, path(FilePickerPath), acceptCandidate

    var point: PointDTO? {
        switch self {
        case .click(let point), .scroll(let point), .scrollBy(let point, _): point
        case .field(let field): field.center
        case .path(let entry): entry.sheet.fieldPoint
        default: nil
        }
    }
}

protocol WorkflowDesktop: Actor {
    func sample(recognize: Bool) async throws -> WorkflowView
    func send(_ action: WorkflowInput, on view: WorkflowView) async throws
    func delay(_ ms: Int) async throws
}

protocol WorkflowGateway: WorkflowDesktop {
    func workflowTarget() async throws -> ObservedDesktop
    func teachingView() async throws -> WorkflowView
    func workflowResult(_ view: WorkflowView) async throws -> ComputerController.CapturedObservation
}

extension ComputerController: WorkflowGateway {
    func workflowTarget() async throws -> ObservedDesktop { try await currentDesktop(pointer: nil) }

    func delay(_ ms: Int) async throws { try await wait(milliseconds: ms) }

    private func workflowCapture() async throws -> CapturedObservation {
        guard !hasPendingReceipt else { throw WorkflowError.interrupted }
        let current = try await currentDesktop(pointer: nil)
        guard let window = current.frame, current.sharingDisabled == false,
              let id = current.window, id > 0, window.width >= 320, window.height >= 90,
              current.displays.contains(where: { Self.contains($0.frame, window) })
        else { throw WorkflowError("Need an unobscured foreground window on one display. Observe again.") }
        let options = ObservationOptions(displayID: nil, region: window, maxImageWidth: 2048,
                                         format: .jpeg, jpegQuality: 0.86, waitForText: nil)
        let result = try await observe(options: options, toolName: "observe_screen", keepLive: true, workflowSample: true)
        guard result.desktop == current else { throw WorkflowError.interrupted }
        return result
    }

    func sample(recognize: Bool) async throws -> WorkflowView {
        let movement = CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved)
        let result = try await workflowCapture()
        guard let frame = result.workflowFrame, let bundle = result.metadata.activeApplication.bundleIdentifier,
              let digest = FrameFingerprint.digest(frame) else { throw WorkflowError.interrupted }
        let window = result.metadata.captureRegionGlobal
        let lines = recognize ? try await WorkflowLine.scan(frame, window: window) : []
        guard CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved) == movement else {
            throw WorkflowError.interrupted
        }
        return WorkflowView(desktop: result.desktop, bundle: bundle, window: window, digest: digest, lines: lines, movement: movement)
    }

    func workflowResult(_ view: WorkflowView) async throws -> CapturedObservation {
        let result = try await workflowCapture()
        guard let image = result.workflowFrame, result.desktop == view.desktop,
              FrameFingerprint.digest(image) == view.digest, try await currentDesktop(pointer: nil) == view.desktop
        else { throw WorkflowError.interrupted }
        let options = ObservationOptions(displayID: nil, region: view.window, maxImageWidth: 2048,
                                         format: .jpeg, jpegQuality: 0.86, waitForText: nil)
        let data = try Self.renderObservation(image, region: view.window, width: image.width, height: image.height,
                                             cursor: result.metadata.virtualCursorGlobal, trail: [], options: options)
        var metadata = result.metadata
        metadata.encodedByteCount = data.count
        return .init(metadata: metadata, desktop: view.desktop, imageData: data, mimeType: "image/jpeg")
    }

    func send(_ action: WorkflowInput, on view: WorkflowView) async throws {
        guard !hasPendingReceipt else { throw WorkflowError.interrupted }
        if let point = action.point {
            _ = try await moveVirtualCursor(to: point, duration: 0, steps: 2)
            try await wait(milliseconds: 60)
        }
        guard try await view.sameFrame(sample(recognize: false)) else { throw WorkflowError.interrupted }
        let current = try await currentDesktop(pointer: action.point, navigation: action.point != nil)
        try view.desktop.validate(current, pointer: action.point)
        guard CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved) == view.movement else {
            throw WorkflowError.interrupted
        }
        try Task.checkCancellation()
        try Keyboard.ModifierState.current.requireReleased()
        switch action {
        case .field(let field): try await sendField(field, view: view)
        case .click(let p): try await postVisualStep(.click(p))
        case .scroll(let p): try await postVisualStep(.scroll(p, -240))
        case .scrollBy(let p, let delta): try await postVisualStep(.scroll(p, delta))
        case .slash: try pressKeys(["/"])
        case .acceptCandidate: try pressKeys(["return"])
        case .path(let path):
            let response = try await observe(options: path.options, toolName: "enter_file_path", filePath: path) {
                try await $0.enterFilePath(path)
            }
            guard response.metadata.visualResponse?.state == .filePathVisible else {
                throw WorkflowError("Path unconfirmed. Do not send Return or enter it again.")
            }
        }
    }
}
