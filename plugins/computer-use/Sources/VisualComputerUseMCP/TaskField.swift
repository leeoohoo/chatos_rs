@preconcurrency import CoreGraphics
import Foundation
import MCP

// Supplied from the current verified image only. The learned rule stores
// the neighbouring caption and slot, never this rectangle or the value.
struct TaskField: Sendable {
    let region: RectDTO
    let value: String
    var center: PointDTO { .init(x: region.x + region.width / 2, y: region.y + region.height / 2) }

    func label(in view: WorkflowView) throws -> String {
        guard ComputerController.contains(view.window, region) else { throw WorkflowError.evidence }
        let box = CGRect(x: region.x - view.window.x, y: region.y - view.window.y, width: region.width, height: region.height)
        guard !view.lines.contains(where: { $0.rect.intersects(box) }) else { throw WorkflowError.evidence }
        let neighbours = view.lines.filter {
            let gap = box.minX - $0.rect.maxX
            return gap >= 0 && gap <= 160 && abs($0.rect.midY - box.midY) < box.height / 2
        }
        guard neighbours.count == 1, let line = neighbours.first, line.text.utf16.count <= 128,
              !TaskRule.risky(line.text), !["password", "pin", "secret", "token", "passcode", "key", "otp",
                                            "密码", "验证码", "密钥", "口令", "令牌", "卡号"].contains(where: line.text.lowercased().contains)
        else { throw WorkflowError.evidence }
        return try view.unique([line.text]).text
    }

    func hasEcho(in view: WorkflowView) -> Bool {
        guard let line = try? view.unique([value]) else { return false }
        let rect = line.rect.offsetBy(dx: view.window.x, dy: view.window.y)
        return CGRect(x: region.x, y: region.y, width: region.width, height: region.height).contains(rect)
    }
}

extension MCPService {
    static func fieldExpectation(
        _ args: [String: Value], target: ObservedDesktop?, observedRegion: RectDTO?
    ) throws -> TextExpectation? {
        guard args["verify_field"] == true else { return nil }
        guard let text = args["text"]?.stringValue, let id = args["observation_id"]?.stringValue, !id.isEmpty,
              args["wait_for_text"] == nil, args["capture_after"] == nil || args["capture_after"] == true,
              let target, target.sharingDisabled == false, (target.window ?? 0) > 0,
              let window = target.frame, let observedRegion, let region = try requestedRegion(args),
              (16...1600).contains(region.width), (10...100).contains(region.height),
              ComputerController.contains(window, region), ComputerController.contains(observedRegion, region) else {
            throw VisualComputerUseError.invalidArgument(
                "verify_field needs the latest observation_id and a tight region inside the observed foreground window. Keep capture enabled and omit wait_for_text."
            )
        }
        return try TextExpectation(field: text)
    }

    func taskField(_ raw: Value, observation: Value?, rule: TaskRule, values: TaskValues, view: WorkflowView) throws -> TaskField {
        guard rule.mode == .field, let observation, let slot = rule.events.first?.slot, let text = values.fields[slot],
              let fields = raw.objectValue, Set(fields.keys) == ["x", "y", "width", "height"] else { throw WorkflowError.invalid }
        let args: WorkflowArgs = ["region": raw, "verify_field": true, "text": .string(text), "observation_id": observation]
        guard try Self.fieldExpectation(args, target: view.desktop, observedRegion: observedRegion) != nil,
              let region = try Self.requestedRegion(args) else { throw WorkflowError.invalid }
        let field = TaskField(region: region, value: text)
        guard try field.label(in: view) == rule.resolve(in: view, values: values)?.text else { throw WorkflowError.evidence }
        return field
    }
}

extension ComputerController {
    func sendField(_ field: TaskField, view: WorkflowView) async throws {
        let options = ObservationOptions(displayID: nil, region: field.region, maxImageWidth: 0, format: .jpeg,
                                         jpegQuality: 0.86, waitForText: try TextExpectation(field: field.value))
        let result = try await observe(options: options, toolName: "type_text", settleMS: 80) { controller in
            let current = try await controller.currentDesktop(pointer: field.center, navigation: true)
            try view.desktop.validate(current, pointer: field.center)
            guard CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved) == view.movement else {
                throw WorkflowError.interrupted
            }
            try Task.checkCancellation()
            try await controller.typeText(Keyboard.TextInput(field.value), target: view.desktop)
        }
        try MCPService.verifyTextDestination(view.desktop, after: result.desktop)
        guard result.metadata.visualResponse?.state == .fieldVisible else {
            throw WorkflowError("Field unconfirmed. Observe without typing again.")
        }
    }
}
