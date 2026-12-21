import Foundation

/// Accept arithmetic only. No scripting, function lookup or variable substitution.
struct QuickCalculation {
    private let input: [Character]
    private var index = 0
    private var operations = 0

    static func evaluate(_ text: String) -> String? {
        guard text.utf8.count <= 256 else { return nil }
        var parser = Self(input: Array(text))
        let explicit = parser.take("=")
        guard let value = parser.expression(), parser.index == parser.input.count,
              value.isFinite, parser.operations > 0 || explicit else { return nil }
        return String(format: "%.14g", value == 0 ? 0 : value)
    }

    private mutating func take(_ ch: Character) -> Bool {
        while index < input.count && input[index].isWhitespace { index += 1 }
        guard index < input.count, input[index] == ch else { return false }
        index += 1
        return true
    }

    private mutating func expression() -> Double? {
        guard var value = product() else { return nil }
        while true {
            let add = take("+")
            guard add || take("-") else { return value }
            guard let next = product() else { return nil }
            value = add ? value + next : value - next
            operations += 1
        }
    }

    private mutating func product() -> Double? {
        guard var value = factor() else { return nil }
        while true {
            let multiply = take("*") || take("×")
            guard multiply || take("/") || take("÷") else { return value }
            guard let next = factor(), multiply || next != 0 else { return nil }
            value = multiply ? value * next : value / next
            operations += 1
        }
    }

    private mutating func factor() -> Double? {
        if take("-") { return factor().map { -$0 } }
        if take("+") { return factor() }
        if take("(") {
            guard let value = expression(), take(")") else { return nil }
            return value
        }
        let start = index
        while index < input.count, input[index].isNumber || input[index] == "." { index += 1 }
        return Double(String(input[start..<index]))
    }
}
