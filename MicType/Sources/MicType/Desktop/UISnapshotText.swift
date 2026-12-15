import Foundation

// 给规划模型看的紧凑文字：一行一个元素 / 一行一条菜单命令，省 token。
// 这段文字只进 prompt，不上界面，所以固定英文、不走 tr()。
//
//   app: Finder | window: "Downloads"
//   note: showing 150 of 349 elements
//   e1 button "Back"
//   e2 search "Search" = "abc"
//   e3 secure "Password"
//   e4 checkbox "Wrap lines" = on
//   menu: File > New Window
//   menu: File > Export as PDF…

enum UISnapshotText {

    static func serialize(_ s: UISnapshot, stats: UISnapshotStats? = nil) -> String {
        var lines: [String] = []
        var header = "app: \(quoteIfNeeded(s.appName))"
        if let t = s.windowTitle { header += " | window: \(quote(t))" }
        lines.append(header)
        if s.windowUnreadable {
            lines.append("note: window content unreadable; use menu commands or shortcuts")
        } else if let stats, stats.truncated {
            switch stats.truncation {
            case .elementCap:
                lines.append("note: showing \(s.elements.count) of \(stats.elementsFound) elements")
            case .nodeCap, .timeBudget:
                lines.append("note: window only partly read; more elements may exist")
            case .none:
                break
            }
        }
        for e in s.elements {
            lines.append(elementLine(ref: e.ref, role: e.role, label: e.label, value: e.isSecure ? nil : e.value))
        }
        // 灰掉的菜单项不写：模型点不了它们，写了只费 token（执行时撞上会如实报「现在不可用」）
        for m in s.menuItems where m.enabled {
            lines.append(menuLine(m))
        }
        if let stats, stats.menuTruncated {
            lines.append("note: menu list truncated")
        }
        return lines.joined(separator: "\n")
    }

    /// `menu: File > Export as PDF…`（不可用的项由 serialize 过滤掉；这里留着标记以防单独调用）
    static func menuLine(_ m: MenuItemInfo) -> String {
        "menu: " + m.path.joined(separator: " > ") + (m.enabled ? "" : " (disabled)")
    }

    /// `e12 button "Export"` / `e13 textfield "Search" = "abc"`；没名字就不写引号
    static func elementLine(ref: String, role: String, label: String, value: String?) -> String {
        var line = "\(ref) \(UIElementRules.kind(ofRole: role))"
        if !label.isEmpty { line += " \(quote(label))" }
        if let v = value {
            // 开关 / 数字不加引号（on / off / 42），文字加
            let bare = ["on", "off", "mixed"].contains(v) || Double(v) != nil
            line += " = " + (bare ? v : quote(v))
        }
        return line
    }

    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func quoteIfNeeded(_ s: String) -> String {
        s.contains(" ") || s.contains("\"") ? quote(s) : s
    }
}
