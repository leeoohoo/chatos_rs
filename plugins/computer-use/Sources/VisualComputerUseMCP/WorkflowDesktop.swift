@preconcurrency import CoreGraphics
import Foundation

enum WorkflowInput: Sendable {
    case field(TaskField)
    case click(PointDTO), scroll(PointDTO), scrollBy(PointDTO, Int32), slash, path(FilePickerPath), acceptCandidate(FilePickerPath)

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
    // Path entry includes its own two-read, post-OCR confirmation. Return
    // that exact frame, so the runner never substitutes a later candidate.
    func send(_ action: WorkflowInput, on view: WorkflowView) async throws -> WorkflowView?
    func checkCandidate(_ entry: FilePickerPath, on view: WorkflowView) async throws
    func delay(_ ms: Int) async throws
}

extension WorkflowDesktop {
    // A desktop without a separate field verifier must match every pixel.
    func checkCandidate(_ entry: FilePickerPath, on view: WorkflowView) async throws {
        try await view.requireSameFrame(sample(recognize: false))
    }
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
        guard result.desktop.sameDestination(as: current) else {
            throw WorkflowError("Window identity or geometry changed during capture.")
        }
        guard result.desktop.revision == current.revision else {
            throw WorkflowError("Input changed during capture.")
        }
        return result
    }

    func sample(recognize: Bool) async throws -> WorkflowView {
        let movement = CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved)
        let result = try await workflowCapture()
        guard let frame = result.workflowFrame, let bundle = result.metadata.activeApplication.bundleIdentifier,
              let digest = FrameFingerprint.digest(frame) else { throw WorkflowError.interrupted }
        let window = result.metadata.captureRegionGlobal
        let lines = recognize ? try await WorkflowLine.scan(frame, window: window, chrome: bundle == "com.google.Chrome") : []
        guard CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved) == movement else {
            throw WorkflowError("Pointer moved during capture or recognition.")
        }
        return WorkflowView(desktop: result.desktop, bundle: bundle, window: window, digest: digest, lines: lines, movement: movement)
    }

    func workflowResult(_ view: WorkflowView) async throws -> CapturedObservation {
        let result = try await workflowCapture()
        guard let image = result.workflowFrame, result.desktop == view.desktop,
              FrameFingerprint.digest(image) == view.digest, try await currentDesktop(pointer: nil) == view.desktop,
              CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved) == view.movement
        else { throw WorkflowError.interrupted }
        let options = ObservationOptions(displayID: nil, region: view.window, maxImageWidth: 2048,
                                         format: .jpeg, jpegQuality: 0.86, waitForText: nil)
        let data = try Self.renderObservation(image, region: view.window, width: image.width, height: image.height,
                                             cursor: result.metadata.virtualCursorGlobal, trail: [], options: options)
        var metadata = result.metadata
        metadata.encodedByteCount = data.count
        return .init(metadata: metadata, desktop: view.desktop, imageData: data, mimeType: "image/jpeg")
    }

    func checkCandidate(_ entry: FilePickerPath, on view: WorkflowView) async throws {
        guard let proof = view.pathReceipt else { throw WorkflowError.interrupted }
        try await entry.verifyCandidate(proof, digest: view.digest, body: view.sheetBody) {
            let result = try await self.workflowCapture()
            guard entry.sheet.isCurrent(result.desktop), result.desktop == view.desktop,
                  CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved) == view.movement,
                  let image = result.workflowFrame else { throw WorkflowError.interrupted }
            return image
        }
    }

    func send(_ action: WorkflowInput, on view: WorkflowView) async throws -> WorkflowView? {
        guard !hasPendingReceipt else { throw WorkflowError.interrupted }
        let hit: PointDTO?
        switch action {
        case .slash:
            hit = try view.hit(view.picker())
        case .acceptCandidate:
            guard view.pathReceipt != nil else { throw WorkflowError.interrupted }
            hit = PointDTO(x: view.window.x + 32, y: view.window.y + 17)
        case .path:
            // Path entry places the reticle away from the edit box itself.
            hit = action.point
        default:
            hit = action.point
            if let hit {
                _ = try await moveVirtualCursor(to: hit, duration: 0, steps: 2)
                try await wait(milliseconds: 60)
            }
        }
        switch action {
        case .acceptCandidate(let entry): try await checkCandidate(entry, on: view)
        case .path:
            // FilePickerPath.run itself acquires two new frames and checks
            // the label, lone slash, suggestion and target before posting.
            break
        default: try await view.requireSameFrame(sample(recognize: false))
        }
        let current = try await currentDesktop(pointer: hit, navigation: hit != nil)
        try view.desktop.validate(current, pointer: hit)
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
            guard path.requireSelection, path.sheet.isCurrent(view.desktop) else { throw WorkflowError.interrupted }
            let response = try await observe(options: path.options, toolName: "enter_file_path", filePath: path,
                                             workflowSample: true) { controller in
                guard CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved) == view.movement else {
                    throw WorkflowError.interrupted
                }
                try await controller.enterFilePath(path)
            }
            guard let receipt = response.metadata.visualResponse,
                  receipt.state == .filePathVisible || receipt.state == .filePathBreadcrumb,
                  let image = response.workflowFrame, let digest = FrameFingerprint.digest(image),
                  path.sheet.isCurrent(response.desktop), response.metadata.activeApplication.bundleIdentifier == view.bundle,
                  CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved) == view.movement else {
                throw WorkflowError("Path unconfirmed. Do not send Return or enter it again.")
            }
            return WorkflowView(desktop: response.desktop, bundle: view.bundle, window: path.sheet.frame,
                                digest: digest, lines: [], movement: view.movement, pathReceipt: receipt,
                                sheetBody: path.bodySample(image))
        }
        return nil
    }
}
