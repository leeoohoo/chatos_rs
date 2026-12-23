import Foundation
import MCP

/// One goal in one window. No arbitrary input events or actions supplied by OCR.
struct VisualSteps: Sendable {
    enum Route: Equatable, Sendable {
        case navigate([String])
        case scroll(Int32, limit: Int)
    }

    let id: String
    let route: Route
    let expected: TextExpectation
    let stop: TextExpectation?
    let chinese: Bool

    init(_ args: [String: Value]) throws {
        let common: Set<String> = ["observation_id", "expect_text", "stop_on_text"]
        guard let id = args["observation_id"]?.stringValue, !id.isEmpty,
              let goal = args["expect_text"]?.stringValue else { throw Self.invalid }
        self.id = id
        expected = try TextExpectation(goal)
        guard !Self.loadingLine(goal) else { throw Self.invalid }
        stop = try args["stop_on_text"].map { try TextExpectation($0.stringValue ?? "") }
        guard expected != stop else { throw Self.invalid }
        if let raw = args["navigation_labels"]?.arrayValue {
            let labels = raw.compactMap(\.stringValue)
            guard Set(args.keys).subtracting(common) == ["navigation_labels"],
                  (1...4).contains(raw.count), labels.count == raw.count, Set(labels).count == labels.count,
                  let first = labels.first, labels.allSatisfy({ [expected, stop] in
                      LabelNavigation.labels.contains($0) && Self.hasChinese($0) == Self.hasChinese(first)
                          && !expected.matches($0) && stop?.matches($0) != true
                  }) else { throw Self.invalid }
            route = .navigate(labels)
            chinese = Self.hasChinese(first) || Self.hasChinese(goal) || Self.hasChinese(args["stop_on_text"]?.stringValue)
        } else {
            guard Set(args.keys).subtracting(common).isSubset(of: ["scroll_y", "max_scrolls"]),
                  let delta = args["scroll_y"]?.intValue, (-500 ... -80).contains(delta) || (80...500).contains(delta),
                  let limit = (args["max_scrolls"] ?? 3).intValue, (1...5).contains(limit) else { throw Self.invalid }
            route = .scroll(Int32(delta), limit: limit)
            chinese = Self.hasChinese(goal) || Self.hasChinese(args["stop_on_text"]?.stringValue)
        }
    }

    // A full-page loader can change a large area without moving the list.
    // Keep waiting for real content even when the loader itself is static.
    static func loadingLine(_ line: String) -> Bool {
        let label = line.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .…。"))
        return ["loading", "please wait", "loading more", "加载中", "正在加载", "请稍候", "请稍等"].contains(label)
    }

    private static func hasChinese(_ line: String?) -> Bool {
        line?.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) } == true
    }

    private static var invalid: VisualComputerUseError {
        .invalidArgument("Use the latest observation_id, a distinct expected line and either 1–4 unique supported navigation labels in one language or a bounded vertical scroll. No actions sent.")
    }

    static let tool = Tool(
        name: "run_visual_steps",
        title: "Navigate or scroll to verified text",
        description: """
        One local run in the last visible window and crop. Require visualStepsReady=true. Choose a known reversible
        sidebar/tab path (each click must reveal the next label), OR scroll at the verified virtual cursor to find
        text. Stops on interference, ambiguity, timeout or a failure line. Only the final image is returned.
        Never use for dialogs, editing, uploading, submitting, approving, or sending. Verify the final screenshot.
        """,
        inputSchema: .object([
            "type": "object", "additionalProperties": false,
            "required": ["observation_id", "expect_text"],
            "oneOf": [.object(["required": ["navigation_labels"]]), .object(["required": ["scroll_y"]])],
            "properties": .object([
                "observation_id": .object(["type": "string", "minLength": 1]),
                "navigation_labels": .object([
                    "type": "array", "uniqueItems": true, "minItems": 1, "maxItems": 4,
                    "items": .object(["type": "string", "enum": .array(LabelNavigation.labels.map(Value.string))])
                ]),
                "scroll_y": .object([
                    "type": "integer", "minimum": -500, "maximum": 500,
                    "description": "Signed pixel step. -80 to -500 down, 80 to 500 up. First verify the pointer in the scroll area."
                ]),
                "max_scrolls": .object(["type": "integer", "minimum": 1, "maximum": 5, "default": 3]),
                "expect_text": .object([
                    "type": "string", "minLength": 2, "maxLength": 128,
                    "description": "Unique exact destination line, distinct from the labels. No secrets, loading text or guesses."
                ]),
                "stop_on_text": .object([
                    "type": "string", "minLength": 2, "maxLength": 128,
                    "description": "Optional exact error line that must stop the run, even when the destination is visible."
                ])
            ])
        ]), annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)
    )
}

struct VisualStepsReport: Codable, Sendable, Equatable {
    enum Reason: String, Codable, Sendable {
        case verified, ambiguous, timeout, unchanged, interrupted
        case stopText = "stop_text"
        case limit = "scroll_limit"
        case recognitionUnavailable = "recognition_unavailable"
    }

    let reason: Reason
    let actionsPosted: Int
    let elapsedMS: Int

    var guidance: String {
        let progress = "visualSteps=\(reason.rawValue) actionsPosted=\(actionsPosted) elapsedMS=\(elapsedMS)"
        if reason == .verified { return progress + " Destination line visible. Verify context in the final image." }
        return progress + " Stopped. Do not replay. Call observe_screen and check the current state before further input."
    }
}
