import Foundation
import MCP

// Values only live for one demonstration or call. A repeated input, control
// caption and receipt can all depend on the same slot.
struct TaskValues: Sendable, Equatable {
    private(set) var fields: [String: String] = [:]

    init(_ value: Value? = nil) throws {
        guard let value else { return }
        guard let args = value.objectValue, args.count <= 32 else { throw WorkflowError.invalid }
        for key in args.keys.sorted() {
            let text = try args.line(key)
            guard WorkflowTemplate.validID(key), !fields.values.contains(text) else { throw WorkflowError.invalid }
            fields[key] = text
        }
    }

    mutating func slot(_ value: String, prefix: String) throws -> String {
        if let key = fields.first(where: { $0.value == value })?.key { return key }
        guard fields.count < 32 else { throw WorkflowError.invalid }
        var index = 1
        while fields["\(prefix)_\(index)"] != nil { index += 1 }
        let key = "\(prefix)_\(index)"
        fields[key] = value
        return key
    }
}

// A template never contains the literal line. Compare an ordered sequence
// of fixed fragments and slots. No regex, interpolation or substring lookup
// is ever used to locate a control on screen.
struct TaskPattern: Codable, Sendable, Equatable {
    let slots: [String]
    let fingerprint: String
    let filenames: [Int]

    init(_ text: String, values: TaskValues, allowing names: Set<String>? = nil) {
        var candidates: [(key: String, value: String, derived: Bool)] = []
        let fields = values.fields.filter { names?.contains($0.key) ?? true }
        for (key, value) in fields {
            candidates.append((key, value, false))
            if value.hasPrefix("/"), let file = value.split(separator: "/").last, file.contains("."),
               !fields.values.contains(String(file)), fields.values.filter({ $0.hasSuffix("/" + file) }).count == 1 {
                candidates.append((key, String(file), true))
            }
        }
        candidates.sort { $0.value.utf8.count > $1.value.utf8.count }
        var keys: [String] = [], fragments: [String] = [], derived: [Int] = []
        var head = text.startIndex, cursor = head
        while cursor < text.endIndex && !candidates.isEmpty {
            let found = candidates.first { item in
                guard text[cursor...].hasPrefix(item.value) else { return false }
                let end = text.index(cursor, offsetBy: item.value.count)
                // Do not bind e.g. 12 in a longer reference 123, or a letter in a word.
                func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }
                if cursor != text.startIndex, word(text[cursor]), word(text[text.index(before: cursor)]) { return false }
                if end != text.endIndex, word(text[text.index(before: end)]), word(text[end]) { return false }
                return true
            }
            if let found {
                fragments.append(String(text[head..<cursor]))
                if found.derived { derived.append(keys.count) }
                keys.append(found.key)
                cursor = text.index(cursor, offsetBy: found.value.count)
                head = cursor
            } else {
                cursor = text.index(after: cursor)
            }
        }
        fragments.append(String(text[head...]))
        filenames = derived
        slots = keys
        fingerprint = workflowDigest(fragments)
    }

    func validate() throws {
        guard filenames == Array(Set(filenames)).sorted(), filenames.allSatisfy(slots.indices.contains),
              slots.count <= 16, slots.allSatisfy(WorkflowTemplate.validID),
              fingerprint.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw WorkflowError.invalid }
    }

    func matches(_ text: String, _ values: TaskValues) -> Bool {
        guard text.utf16.count <= 256 else { return false }
        if slots.isEmpty { return workflowDigest([text]) == fingerprint }
        guard let first = slots.first, let value = values.fields[first],
              filenames.first == 0 || text.contains(value) else { return false }
        return self == Self(text, values: values, allowing: Set(slots))
    }

    func present(in view: WorkflowView, _ values: TaskValues) -> Bool {
        view.lines.contains { matches($0.text, values) }
    }

    func unique(in view: WorkflowView, _ values: TaskValues) throws -> WorkflowLine {
        let matches = view.lines.filter { matches($0.text, values) }
        guard matches.count == 1, let line = matches.first else { throw WorkflowError.evidence }
        return try view.unique([line.text])
    }
}

struct TaskEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case click, scroll, type_text, key_press, enter_file_path, select_file, activate_application, run_visual_steps
    }
    let kind: Kind
    var slot: String?
}

struct TaskRule: Codable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable { case navigate, scroll, field, checkpoint }
    let mode: Mode
    let events: [TaskEvent]
    let bundle: String
    let destination: String
    let sameWindow: Bool
    let requiresContext: Bool
    let target: TaskPattern?
    let row: TaskRow?
    let receipt: TaskPattern
    var delta: Int?
    var navigationAreaOnly: Bool?

    static func navigationArea(_ line: WorkflowLine, in view: WorkflowView) -> Bool {
        LabelNavigation.labels.contains(line.text) &&
            (line.rect.midX <= min(320, view.window.width * 0.35) ||
             line.rect.midY <= min(200, view.window.height * 0.30))
    }

    var slots: Set<String> {
        let targets = (target?.slots ?? []) + (row?.anchor.slots ?? [])
        return Set(events.compactMap(\.slot) + targets + receipt.slots)
    }

    func validate() throws {
        for app in [bundle, destination] {
            guard app.wholeMatch(of: /[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+)+/) != nil else { throw WorkflowError.invalid }
        }
        guard (1...64).contains(events.count), !sameWindow || bundle == destination else { throw WorkflowError.invalid }
        for event in events {
            if event.kind == .select_file && event.slot == nil { throw WorkflowError.invalid }
            if let slot = event.slot {
                guard WorkflowTemplate.validID(slot), [.type_text, .enter_file_path, .select_file].contains(event.kind) else {
                    throw WorkflowError.invalid
                }
            }
        }
        if let row {
            guard target != nil else { throw WorkflowError.invalid }
            try row.anchor.validate()
        }
        try target?.validate()
        try receipt.validate()
        if navigationAreaOnly == true, mode != .navigate { throw WorkflowError.invalid }
        switch mode {
        case .navigate:
            guard sameWindow, events == [.init(kind: .click)], target != nil, delta == nil else { throw WorkflowError.invalid }
        case .scroll:
            guard sameWindow, events == [.init(kind: .scroll)], target != nil,
                  let delta, (80...500).contains(delta.magnitude) else { throw WorkflowError.invalid }
        case .field:
            guard sameWindow, events.count == 1, events[0].kind == .type_text, let key = events[0].slot,
                  target?.slots.isEmpty == true, row == nil, receipt.slots == [key], receipt.filenames.isEmpty,
                  receipt.fingerprint == workflowDigest(["", ""]), delta == nil else { throw WorkflowError.invalid }
        case .checkpoint:
            guard delta == nil else { throw WorkflowError.invalid }
        }
    }

    // Human review of a reversible navigation step is required too. Never
    // trust the classification from an old screen or an edited local file.
    static func risky(_ label: String) -> Bool {
        let key = label.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
        return key.isEmpty || [
            "确认", "确定", "同意", "授权", "允许", "删除", "移除", "清空", "注销", "退出", "发送", "分享", "转发", "提交",
            "上传", "下载", "发布", "支付", "付款", "转账", "下单", "购买", "订阅", "保存", "修改", "更新", "创建", "新增",
            "运行", "执行", "安装", "导入", "导出", "撤销", "邀请", "登录", "绑定", "重置", "应用", "完成", "启用", "禁用", "校验并预览", "提交审核",
            "delete", "remove", "erase", "clear", "trash", "send", "share", "post", "publish", "submit", "upload",
            "download", "export", "import", "save", "update", "create", "confirm", "approve", "allow", "authorize",
            "grant", "accept", "agree", "enable", "disable", "install", "run", "execute", "reset", "revoke", "invite",
            "sign", "login", "logout", "pay", "buy", "order", "purchase", "subscribe", "transfer", "apply", "deploy", "checkout", "merge"
        ].contains(where: { key.contains($0) }) || ["ok", "yes", "done", "continue", "go", "open", "打开", "继续"].contains(key)
    }
}

extension WorkflowTemplate {
    var rules: [TaskRule] { steps.compactMap(\.rule) }
    var slots: Set<String> { Set(rules.flatMap(\.slots)) }

    func validateTask() throws {
        guard rules.count == steps.count, rules.first?.bundle == bundle, rules.first?.requiresContext == true,
              rules.reduce(0, { $0 + $1.events.count }) <= 64, slots.count <= 32 else { throw WorkflowError.invalid }
        for (left, right) in zip(rules, rules.dropFirst()) {
            guard left.destination == right.bundle else { throw WorkflowError.invalid }
        }
    }

    func taskSummary() -> [Value] {
        var first = 1
        return rules.enumerated().map { index, node in
            defer { first += node.events.count }
            return .object(["step": .int(index + 1), "firstAction": .int(first), "mode": .string(node.mode.rawValue),
                     "events": .array(node.events.map { .string($0.kind.rawValue) }),
                     "inputs": .array(node.events.compactMap(\.slot).map(Value.string)),
                     "targetSlots": .array((node.target?.slots ?? []).map(Value.string)),
                     "rowSlots": .array((node.row?.anchor.slots ?? []).map(Value.string)),
                     "receiptSlots": .array(node.receipt.slots.map(Value.string)),
                     "app": .string(node.bundle), "destination": .string(node.destination)])
        }
    }
}
