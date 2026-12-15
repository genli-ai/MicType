import Foundation

// UISnapshot → 给规划模型看的紧凑文字。
// 界面读取那一块会提供自己的序列化器；这里是规划器约定的格式 + 一份默认实现
// （单测与 live 评测用它，集成方可以经 DesktopPlanner.snapshotSerializer 换掉）。
//
// 格式：
//   app: Mail | window: "New Message"
//   e12 button "Export"
//   e13 textfield "Search" = "abc"
//   e14 securefield "Password"
//   menu: File > Export as PDF…
//   window: unreadable
enum PlanSnapshotText {

    /// 元素 / 菜单行数上限：控制 token（UAE 链路上每多 1k 输入 token 都是可感知的延迟）
    static let maxElements = 120
    static let maxMenuItems = 160
    /// 单个标签的长度上限：标签是第三方写的，长文本多半是注入或正文，不是按钮名
    static let maxLabelLength = 80

    static func serialize(_ snapshot: UISnapshot) -> String {
        var lines: [String] = []
        var header = "app: " + clean(snapshot.appName, limit: 60)
        if let title = snapshot.windowTitle, !title.isEmpty {
            header += " | window: " + quoted(title, limit: 100)
        }
        lines.append(header)
        if snapshot.windowUnreadable {
            lines.append("window: unreadable")
        }
        for element in snapshot.elements.prefix(maxElements) {
            var line = element.ref + " " + roleName(element) + " " + quoted(element.label)
            // 密码框的值永不进提示词：isSecure 与 role 任一说是密码框就算
            let secure = element.isSecure || element.role == "AXSecureTextField"
            if let value = element.value, !value.isEmpty, !secure {
                line += " = " + quoted(value, limit: 40)
            }
            lines.append(line)
        }
        if snapshot.elements.count > maxElements {
            lines.append("(\(snapshot.elements.count - maxElements) more elements not shown)")
        }
        // 禁用的菜单项不给模型看：解析器也只认可用的那些（见 PlanParser.matchMenu）
        let enabled = snapshot.menuItems.filter { $0.enabled }
        for item in enabled.prefix(maxMenuItems) {
            lines.append("menu: " + item.path.map { clean($0, limit: 60) }.joined(separator: " > "))
        }
        if enabled.count > maxMenuItems {
            lines.append("(\(enabled.count - maxMenuItems) more menu items not shown)")
        }
        return lines.joined(separator: "\n")
    }

    /// AX 角色 → 短名。密码框不管 role 怎么报都写成 securefield（模型据此知道别碰）
    static func roleName(_ element: UIElementInfo) -> String {
        if element.isSecure { return "securefield" }
        switch element.role {
        case "AXButton", "AXMenuButton": return "button"
        case "AXTextField", "AXSearchField": return "textfield"
        case "AXTextArea": return "textarea"
        case "AXSecureTextField": return "securefield"
        case "AXCheckBox": return "checkbox"
        case "AXSwitch", "AXToggle": return "switch"
        case "AXRadioButton": return "radio"
        case "AXPopUpButton": return "popup"
        case "AXComboBox": return "combobox"
        case "AXLink": return "link"
        case "AXTab", "AXTabButton": return "tab"
        case "AXRow", "AXCell", "AXOutlineRow": return "row"
        case "AXMenuItem": return "menuitem"
        case "AXSlider": return "slider"
        case "AXStaticText": return "text"
        case "AXImage": return "image"
        default:
            let trimmed = element.role.hasPrefix("AX") ? String(element.role.dropFirst(2)) : element.role
            return trimmed.isEmpty ? "element" : trimmed.lowercased()
        }
    }

    /// 屏幕文字进提示词前的清洗：去换行（防止伪造新的一行 / 新的元素）、
    /// 去定界符（防止伪造 <<<结束>>> 跳出数据块）、去控制字符、截断
    static func clean(_ text: String, limit: Int = maxLabelLength) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if CharacterSet.newlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar) {
                scalars.append(" ")
            } else {
                scalars.append(scalar)
            }
        }
        var out = String(scalars)
        for marker in ["<<<", ">>>", "\u{FF1C}\u{FF1C}\u{FF1C}", "\u{FF1E}\u{FF1E}\u{FF1E}"] {
            out = out.replacingOccurrences(of: marker, with: " ")
        }
        out = out.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        if out.count > limit { out = String(out.prefix(limit)) + "\u{2026}" }
        return out
    }

    /// 加引号的标签；内部双引号换成单引号，免得模型把一个标签读成两段
    static func quoted(_ text: String, limit: Int = maxLabelLength) -> String {
        "\"" + clean(text, limit: limit).replacingOccurrences(of: "\"", with: "'") + "\""
    }
}
