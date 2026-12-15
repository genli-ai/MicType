import Foundation

// 模型输出 → DesktopPlan。严格：未知动作、缺字段、快照里没有的 ref / 菜单、非 ISO 日期、
// JSON 之后还有别的字，一律拒——宁可这一次什么都不做，也不执行一份没读懂的计划。
// 只宽容一件事：JSON 外面包了一层 ``` 代码围栏（两家模型都偶尔这么干）。

/// 解析失败的原因。message 是给悬浮窗的一句话；logTag 只含字段名 / ref，不含用户内容，可进日志
enum PlanParseError: Error, Equatable {
    case emptyOutput
    case notJSON
    case trailingContent
    case missingActions
    case noActions
    case badDone
    case tooManyActions(Int)
    case unknownAction(String)
    case missingField(action: String, field: String)
    case badField(action: String, field: String)
    case unknownRef(String)
    case unknownMenu
    case badDate(String)
    case needsScreen(action: String)

    var message: String {
        switch self {
        case .unknownRef, .unknownMenu, .needsScreen:
            return tr("界面对不上，什么都没做", "The screen didn't match, so nothing was done.")
        default:
            return tr("没读懂要做的步骤，什么都没做", "Couldn't read the steps, so nothing was done.")
        }
    }

    var logTag: String {
        switch self {
        case .emptyOutput: return "emptyOutput"
        case .notJSON: return "notJSON"
        case .trailingContent: return "trailingContent"
        case .missingActions: return "missingActions"
        case .noActions: return "noActions"
        case .badDone: return "badDone"
        case .tooManyActions(let n): return "tooManyActions(\(n))"
        case .unknownAction(let t): return "unknownAction(\(t.prefix(24)))"
        case .missingField(let a, let f): return "missingField(\(a).\(f))"
        case .badField(let a, let f): return "badField(\(a).\(f))"
        case .unknownRef(let r): return "unknownRef(\(r.prefix(12)))"
        case .unknownMenu: return "unknownMenu"
        case .badDate(let f): return "badDate(\(f))"
        case .needsScreen(let a): return "needsScreen(\(a))"
        }
    }
}

enum PlanParser {

    /// 解析时的硬上限（远大于 DesktopPlan.maxSteps）：超步数本身交给 SafetyPolicy 整串拒，
    /// 这里只防一份失控的超长输出
    static let hardActionLimit = 32

    /// allowEmpty：后面几轮允许「没有新动作」（done=true 表示前面做的已经够了；done=false 由执行方当死循环收掉）
    /// hasImage：这一轮附了窗口截图（clickAt / typeText 只在这时合法）
    static func parse(_ raw: String, snapshot: UISnapshot?, allowEmpty: Bool = false,
                      hasImage: Bool = false, imagePixels: VisionPixels? = nil) throws -> DesktopPlan {
        let json = try extractJSONObject(raw)
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            throw PlanParseError.notJSON
        }
        guard let list = root["actions"] as? [Any] else { throw PlanParseError.missingActions }
        guard allowEmpty || !list.isEmpty else { throw PlanParseError.noActions }
        guard list.count <= hardActionLimit else { throw PlanParseError.tooManyActions(list.count) }
        // done 缺省 = true（一次性规划，DeepSeek 的 json_object 模式不强制字段）；给了就必须是布尔
        var done = true
        if let raw = root["done"], !(raw is NSNull) {
            // JSONSerialization 把 true/false 解成 NSNumber（与 0/1 同类）：只认真正的布尔
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw PlanParseError.badDone
            }
            done = number.boolValue
        }
        // expectsAudio 同理：缺省 false，给了就必须是布尔
        var expectsAudio = false
        if let raw = root["expectsAudio"], !(raw is NSNull) {
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw PlanParseError.badDone
            }
            expectsAudio = number.boolValue
        }
        var actions: [DesktopAction] = []
        for item in list {
            guard let dict = item as? [String: Any] else { throw PlanParseError.unknownAction("non-object") }
            actions.append(try parseAction(dict, snapshot: snapshot, hasImage: hasImage, imagePixels: imagePixels))
        }
        return DesktopPlan(actions: actions, done: done, expectsAudio: expectsAudio)
    }

    // MARK: - 剥围栏 + 找出唯一的那个 JSON 对象

    /// 去掉首尾空白和一层 ``` 围栏，要求剩下的**恰好**是一个 JSON 对象
    static func extractJSONObject(_ raw: String) throws -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw PlanParseError.emptyOutput }
        if text.hasPrefix("```") {
            // 第一行是 ``` 或 ```json，最后必须以 ``` 收尾
            guard let firstBreak = text.firstIndex(of: "\n") else { throw PlanParseError.notJSON }
            text = String(text[text.index(after: firstBreak)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.hasSuffix("```") else { throw PlanParseError.trailingContent }
            text = String(text.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.first == "{" else { throw PlanParseError.notJSON }
        guard let end = matchingBraceEnd(text) else { throw PlanParseError.notJSON }
        let rest = text[end...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard rest.isEmpty else { throw PlanParseError.trailingContent }
        return String(text[..<end])
    }

    /// 从开头的 { 起找与之配对的 }，返回它之后的位置；字符串里的括号不算
    private static func matchingBraceEnd(_ text: String) -> String.Index? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else {
                switch ch {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 { return text.index(after: index) }
                    if depth < 0 { return nil }
                default: break
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    // MARK: - 单个动作

    private static func parseAction(_ d: [String: Any], snapshot: UISnapshot?, hasImage: Bool,
                                    imagePixels: VisionPixels?) throws -> DesktopAction {
        guard let type = d["action"] as? String else { throw PlanParseError.missingField(action: "?", field: "action") }

        func required(_ field: String) throws -> String {
            guard let raw = d[field] else { throw PlanParseError.missingField(action: type, field: field) }
            guard let value = raw as? String else { throw PlanParseError.badField(action: type, field: field) }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw PlanParseError.missingField(action: type, field: field) }
            return trimmed
        }
        /// 可选字段：缺省、null、空串都算没有；别的类型算错
        func optional(_ field: String) throws -> String? {
            guard let raw = d[field], !(raw is NSNull) else { return nil }
            guard let value = raw as? String else { throw PlanParseError.badField(action: type, field: field) }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func element(_ field: String) throws -> UIElementInfo {
            guard let snapshot = snapshot else { throw PlanParseError.needsScreen(action: type) }
            let ref = try required(field)
            guard let found = snapshot.elements.first(where: { $0.ref == ref }) else {
                throw PlanParseError.unknownRef(ref)
            }
            return found
        }

        switch type {
        case "openApp": return .openApp(name: try required("name"))
        case "openURL":
            let url = try required("url")
            // scheme 合不合规交给 SafetyPolicy（非 http(s) 要「拒」并说原因，不是「没读懂」）
            guard let parsed = URL(string: url), parsed.scheme != nil else {
                throw PlanParseError.badField(action: type, field: "url")
            }
            return .openURL(url)
        case "openPath": return .openPath(query: try required("query"))
        case "openSettings": return .openSettings(pane: try required("pane"))
        case "window":
            guard let placement = WindowPlacement(rawValue: try required("placement")) else {
                throw PlanParseError.badField(action: type, field: "placement")
            }
            return .window(placement)
        case "audioOutput": return .audioOutput(name: try required("name"))
        case "media":
            guard let command = MediaCommand(rawValue: try required("command")) else {
                throw PlanParseError.badField(action: type, field: "command")
            }
            return .media(command, app: try optional("app"))
        case "playSong": return .playSong(query: try required("query"))
        case "note": return .note(title: try optional("title"), body: try required("body"))
        case "reminder":
            let due = try optional("due")
            if let due = due, !isISODate(due) { throw PlanParseError.badDate("due") }
            return .reminder(title: try required("title"), due: due)
        case "calendarEvent":
            let start = try required("start")
            guard isISODate(start), start.contains("T") else { throw PlanParseError.badDate("start") }
            let end = try optional("end")
            if let end = end {
                guard isISODate(end) else { throw PlanParseError.badDate("end") }
                if let s = isoDate(start), let e = isoDate(end), e < s { throw PlanParseError.badDate("end") }
            }
            return .calendarEvent(title: try required("title"), start: start, end: end)
        case "handoffToClaude": return .handoffToClaude(prompt: try required("prompt"))
        case "menu":
            guard let snapshot = snapshot else { throw PlanParseError.needsScreen(action: type) }
            guard let raw = d["path"] else { throw PlanParseError.missingField(action: type, field: "path") }
            guard let path = raw as? [String], !path.isEmpty else {
                throw PlanParseError.badField(action: type, field: "path")
            }
            guard let canonical = matchMenu(path, in: snapshot) else { throw PlanParseError.unknownMenu }
            return .menu(path: canonical)
        case "shortcut":
            guard let keys = normalizeShortcut(try required("keys")) else {
                throw PlanParseError.badField(action: type, field: "keys")
            }
            return .shortcut(keys: keys)
        case "press": return .press(ref: try element("ref").ref)
        case "setValue":
            let target = try element("ref")
            guard let raw = d["text"] else { throw PlanParseError.missingField(action: type, field: "text") }
            guard let text = raw as? String else { throw PlanParseError.badField(action: type, field: "text") }
            // 填空串是合法的（清空搜索框），所以这里不 trim、不要求非空
            return .setValue(ref: target.ref, text: text)
        case "say": return .say(try required("text"))
        case "clickAt":
            guard hasImage else { throw PlanParseError.needsScreen(action: type) }
            // 坐标是截图的像素（2026-12-15 真机：OpenAI 不管提示怎么写都给像素，DeepSeek 照请求里的尺寸给像素）。
            // 边界 = 截图尺寸；不知道尺寸时按截图长边上限兜底。出界算错、不点——宁可失败也不悄悄缩放
            func coordinate(_ field: String, limit: Int) throws -> Int {
                guard let raw = d[field] else { throw PlanParseError.missingField(action: type, field: field) }
                // 只认数字（JSON 布尔也是 NSNumber，排除）；小数四舍五入；截图之外算错
                guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                    throw PlanParseError.badField(action: type, field: field)
                }
                let value = number.doubleValue.rounded()
                guard value.isFinite, value >= 0, value < Double(limit) else {
                    throw PlanParseError.badField(action: type, field: field)
                }
                return Int(value)
            }
            let maxSide = Int(VisionGeometry.maxLongSide)
            return .clickAt(x: try coordinate("x", limit: imagePixels?.width ?? maxSide),
                            y: try coordinate("y", limit: imagePixels?.height ?? maxSide),
                            label: try required("label"))
        case "typeText":
            guard hasImage else { throw PlanParseError.needsScreen(action: type) }
            guard let raw = d["text"] else { throw PlanParseError.missingField(action: type, field: "text") }
            guard let text = raw as? String else { throw PlanParseError.badField(action: type, field: "text") }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PlanParseError.missingField(action: type, field: "text")
            }
            return .typeText(text)
        default:
            throw PlanParseError.unknownAction(type)
        }
    }

    // MARK: - 菜单

    /// 模型给的路径 → 快照里那条**可用**菜单项的原样路径。
    /// 只容忍「...」与「…」、首尾空白、连续空白的差别——别的差一个字都不认
    static func matchMenu(_ path: [String], in snapshot: UISnapshot) -> [String]? {
        let wanted = path.map(menuKey)
        return snapshot.menuItems.first { $0.enabled && $0.path.map(menuKey) == wanted }?.path
    }

    private static func menuKey(_ title: String) -> String {
        title.replacingOccurrences(of: "...", with: "\u{2026}")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // MARK: - 快捷键

    private static let modifierAliases: [String: String] = [
        "cmd": "cmd", "command": "cmd", "\u{2318}": "cmd",
        "ctrl": "ctrl", "control": "ctrl", "\u{2303}": "ctrl",
        "opt": "opt", "option": "opt", "alt": "opt", "\u{2325}": "opt",
        "shift": "shift", "\u{21E7}": "shift",
        "fn": "fn",
    ]
    private static let modifierOrder = ["cmd", "ctrl", "opt", "shift", "fn"]

    private static let keyAliases: [String: String] = [
        "return": "return", "enter": "return", "ret": "return", "\u{21A9}": "return", "\u{2324}": "return",
        "delete": "delete", "backspace": "delete", "\u{232B}": "delete",
        "forwarddelete": "forwarddelete", "fwddelete": "forwarddelete", "del": "forwarddelete",
        "\u{2326}": "forwarddelete",
        "esc": "esc", "escape": "esc", "space": "space", "tab": "tab",
        "up": "up", "down": "down", "left": "left", "right": "right",
        "uparrow": "up", "downarrow": "down", "leftarrow": "left", "rightarrow": "right",
        "home": "home", "end": "end", "pageup": "pageup", "pagedown": "pagedown",
        "plus": "=", "minus": "-", "comma": ",", "period": ".", "slash": "/",
    ]

    /// 「Cmd + Shift + N」→「cmd+shift+n」。规范形：修饰键按 cmd ctrl opt shift fn 排序 + 一个键。
    /// 认不出、没有主键、修饰键重复 → nil（解析器据此拒）
    static func normalizeShortcut(_ raw: String) -> String? {
        let parts = raw.lowercased().split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // 「cmd++」这种写法：最后一段是空的 → 主键是「=」所在的那颗（加号）
        var tokens = parts
        if raw.hasSuffix("++") {
            tokens = Array(parts.dropLast(2)) + ["="]
        }
        var modifiers = Set<String>()
        var key: String?
        for token in tokens {
            guard !token.isEmpty else { return nil }
            if let modifier = modifierAliases[token] {
                guard modifiers.insert(modifier).inserted else { return nil }
            } else {
                guard key == nil, let normalized = normalizeKey(token) else { return nil }
                key = normalized
            }
        }
        guard let mainKey = key else { return nil }
        return (modifierOrder.filter(modifiers.contains) + [mainKey]).joined(separator: "+")
    }

    private static func normalizeKey(_ token: String) -> String? {
        if let alias = keyAliases[token] { return alias }
        if token.count == 1, let scalar = token.unicodeScalars.first, scalar.isASCII,
           !CharacterSet.whitespaces.contains(scalar) {
            return token
        }
        if token.hasPrefix("f"), let n = Int(token.dropFirst()), (1...20).contains(n) { return token }
        return nil
    }

    // MARK: - ISO 8601

    /// YYYY-MM-DD，或 YYYY-MM-DDTHH:MM[:SS[.fff]][Z|±HH:MM]；日期本身也得真实存在（拒 2 月 30 日）
    static func isISODate(_ text: String) -> Bool { isoDate(text) != nil }

    static func isoDate(_ text: String) -> Date? {
        let pattern = #"^(\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,6})?)?(Z|[+-]\d{2}:?\d{2})?)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        func group(_ i: Int) -> Int? {
            guard let r = Range(m.range(at: i), in: text) else { return nil }
            return Int(text[r])
        }
        var components = DateComponents()
        components.year = group(1)
        components.month = group(2)
        components.day = group(3)
        components.hour = group(4) ?? 0
        components.minute = group(5) ?? 0
        components.second = group(6) ?? 0
        guard let hour = components.hour, hour < 24, let minute = components.minute, minute < 60,
              let second = components.second, second < 60 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard components.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: components)
    }
}
