@preconcurrency import CoreGraphics
import Foundation

/// Literal field text and a single blue candidate must describe the same
/// file. Never repair OCR case, punctuation or similar-looking characters.
struct FilePickerEvidence: Sendable {
    let path: String
    let components: [String]
    var filename: String { components.last ?? "" }

    init(_ path: String, allowDirectory: Bool = false) throws {
        let tail = path.dropFirst()
        let folder = allowDirectory && tail.hasSuffix("/")
        components = (folder ? tail.dropLast() : tail).components(separatedBy: "/")
        guard path.hasPrefix("/"), (2...128).contains(path.utf16.count),
              !path.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                      || $0.properties.isBidiControl || (0xF700...0xF8FF).contains($0.value)
              }),
              components.allSatisfy({ part in
                  !["", ".", ".."].contains(part) && part.trimmingCharacters(in: .whitespaces) == part
              }) else {
            throw VisualComputerUseError.invalidArgument("Expected a single absolute file path of 2–128 UTF-16 units without control keys or relative components.")
        }
        self.path = path
    }

    func clipped(_ text: String) -> Bool {
        guard !path.hasSuffix("/"), components.count >= 3, text.utf16.count >= 24, text != path, !text.hasPrefix("/"),
              !text.contains("…"), !text.contains("..."), path.hasSuffix(text) else { return false }
        return text.hasSuffix("/" + components.suffix(2).joined(separator: "/"))
    }

    func matchesBreadcrumb(_ text: String) -> Bool {
        guard !path.contains("…"), !path.contains("..."), !path.contains("›"), !path.contains(">"),
              components.count >= 2, !text.contains("/"), text.contains("›") != text.contains(">") else {
            return false
        }
        let parts = text.components(separatedBy: text.contains("›") ? "›" : ">")
        return parts.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ")) } == components
    }

    func receipt(field: String, row: String, highlighted: Bool) -> VisualResponse.State? {
        guard highlighted else { return nil }
        if field == path {
            return row == filename || row == path || matchesBreadcrumb(row) ? .filePathVisible : nil
        }
        return clipped(field) && matchesBreadcrumb(row) ? .filePathBreadcrumb : nil
    }
}

extension FilePickerPath {
    /// Read two isolated crops. In a Go to Folder panel, whole-window OCR
    /// can change the case of path components or confuse a zero with O.
    func evidence(in frame: CGImage, read: ReadLines) async throws -> VisualResponse.State? {
        let field = try crop(frame, CGRect(x: 9, y: 3, width: sheet.frame.width - 51, height: 30))
        let chinese = file.path.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
        let lines = try await read(field, chinese)
        guard lines.count == 1, let text = lines.first else { return nil }
        if !requireSelection && text == file.path { return .filePathVisible }
        guard text == file.path || file.clipped(text) else { return nil }

        let row = try crop(frame, CGRect(x: 8, y: 65, width: sheet.frame.width - 16, height: 30))
        // Sample the background inside the row's two ends, beyond the
        // icon and text. Do not infer selection just from the OCR content.
        let inset = 13 / (sheet.frame.width - 16)
        let band = CGRect(x: inset, y: 0.3, width: 1 - inset * 2, height: 0.4)
        guard WorkflowLine.highlighted(row, box: band) else { return nil }
        let suggestions = try await read(row, chinese)
        // Some readers split around the arrows. Only join fragments when
        // the separators themselves were recognized and every part matches.
        let candidate = suggestions.joined(separator: " ")
        guard suggestions.count == 1 || file.matchesBreadcrumb(candidate),
              let proof = file.receipt(field: text, row: candidate, highlighted: true) else { return nil }

        // Only the bounded workflow can accept the candidate. Its capture
        // covers the whole sheet. Any further row makes the result ambiguous.
        if requireSelection && sheet.frame.height > 100 {
            let rest = try crop(frame, CGRect(x: 8, y: 95, width: sheet.frame.width - 16, height: sheet.frame.height - 95))
            guard try await read(rest, chinese).isEmpty else { return nil }
        }
        return proof
    }
}
