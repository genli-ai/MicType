import Foundation

// 哪些元素算「可操作」、名字怎么取、值怎么写——纯函数，快照和过期核对共用同一套，
// 否则「快照时叫 Export、核对时算出来叫别的」会把好好的元素误判成「界面变了」。

enum UIElementRules {

    /// 可操作的角色 → 给模型看的短名。
    /// AXRow 收进来：Finder 侧栏、文件列表、设置左栏都是行，「点第二个结果」靠它；
    /// AXCell 不收：网页表格一张就能有上千格，按格子点的需求很少，代价太大。
    /// AXMenuItem 不收：窗口里出现菜单项只在菜单展开时，那份交给 menuItems。
    static let interactiveKinds: [String: String] = [
        "AXButton": "button",
        "AXTextField": "textfield",
        "AXTextArea": "textarea",
        "AXSearchField": "search",
        "AXSecureTextField": "secure",
        "AXLink": "link",
        "AXCheckBox": "checkbox",
        "AXRadioButton": "radio",
        "AXPopUpButton": "popup",
        "AXMenuButton": "menubutton",
        "AXComboBox": "combobox",
        "AXSlider": "slider",
        "AXTab": "tab",
        "AXDisclosureTriangle": "disclosure",
        "AXSwitch": "switch",
        "AXToggle": "switch",
        "AXIncrementor": "stepper",
        "AXColorWell": "colorwell",
        "AXRow": "row",
    ]

    /// 原生列表 / 表格 / 大纲的行与单元格
    static let rowRoles: Set<String> = ["AXRow", "AXCell"]

    /// 行里的文本框（含密码框以外的所有打字角色）：不当作可操作元素收进快照
    static func isRowNameField(_ normalizedRole: String) -> Bool {
        textEntryRoles.contains(normalizedRole)
    }

    /// 能往里打字的角色（setValue 只认这些；press 对它们 = 放光标）
    static let textEntryRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]

    /// 窗口自带的红绿灯按钮：判「窗口读不到」时不算数（自绘界面的 App 只剩这几个）
    static let windowChromeSubroles: Set<String> = [
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton",
    ]

    /// 这些是叶子：不往里走（里面只有图标 / 文字），省节点预算
    static let leafRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField", "AXLink",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXSlider",
        "AXDisclosureTriangle", "AXSwitch", "AXToggle", "AXIncrementor", "AXColorWell",
    ]

    /// 开关类：数值 0/1/2 写成 off/on/mixed
    static let toggleRoles: Set<String> = [
        "AXCheckBox", "AXRadioButton", "AXSwitch", "AXToggle", "AXTab", "AXDisclosureTriangle",
    ]

    /// 统一后的角色：AppKit 和网页的密码框是 AXTextField + 子角色 AXSecureTextField，
    /// 搜索框同理。安全校验只看 role / isSecure，这里统一成一个名字，免得它要懂子角色
    static func normalizedRole(_ a: UIAXAttributes) -> String {
        if a.role == "AXSecureTextField" || a.subrole == "AXSecureTextField" { return "AXSecureTextField" }
        if a.role == "AXTextField" && a.subrole == "AXSearchField" { return "AXSearchField" }
        // 系统设置（SwiftUI）的标签页和开关都是 AXCheckBox，只有子角色不同：
        // 不分开的话模型看到一排 checkbox，分不清「切到这个标签页」和「拨这个开关」
        if a.role == "AXCheckBox" && a.subrole == "AXSegment" { return "AXTab" }
        if a.role == "AXCheckBox" && a.subrole == "AXSwitch" { return "AXSwitch" }
        return a.role
    }

    static func isInteractive(_ a: UIAXAttributes) -> Bool {
        interactiveKinds[normalizedRole(a)] != nil
    }

    static func isSecure(_ a: UIAXAttributes) -> Bool {
        normalizedRole(a) == "AXSecureTextField"
    }

    static func isWindowChrome(_ a: UIAXAttributes) -> Bool {
        a.subrole.map { windowChromeSubroles.contains($0) } ?? false
    }

    static func kind(ofRole role: String) -> String {
        interactiveKinds[role] ?? role.replacingOccurrences(of: "AX", with: "").lowercased()
    }

    // MARK: - 名字

    static let maxLabelLength = 80
    static let maxValueLength = 40
    /// 子元素文字兜底最多读几个节点（快照和核对必须一致）
    static let childTextScan = 8

    /// 兜底名字要看的文字：往下最多两层（行 → 单元格 → 文字），最多读 childTextScan 个节点，
    /// 找到第一段非空的静态文字就停。read 由调用方传：快照里要记节点预算，核对时直接读
    static func textCandidates(of a: UIAXAttributes, read: (UIAXNode) -> UIAXAttributes?) -> [UIAXAttributes] {
        var reads = 0
        var level: [UIAXNode] = Array(a.children.prefix(childTextScan))
        for _ in 0..<2 {
            var next: [UIAXNode] = []
            for n in level {
                guard reads < childTextScan else { return [] }
                reads += 1
                guard let ca = read(n) else { continue }
                // 行里的名字常常是只读文本框（Finder 文件名）：拿它的字当行的名字
                if ca.role == "AXStaticText" || ca.role == "AXTextField" {
                    if !clean((ca.value as? String) ?? ca.title, limit: maxLabelLength).isEmpty { return [ca] }
                } else {
                    next.append(contentsOf: ca.children.prefix(childTextScan))
                }
            }
            level = next
        }
        return []
    }

    /// 名字的第一档：标题 / 描述 / 占位文字 / 帮助，取第一个非空的
    static func primaryLabel(_ a: UIAXAttributes) -> String {
        for s in [a.title, a.description, a.placeholder, a.help] {
            let c = clean(s, limit: maxLabelLength)
            if !c.isEmpty { return c }
        }
        return ""
    }

    /// 完整取名顺序（约 40% 的原生图标按钮第一档是空的，后面几档是便宜的兜底）：
    /// 1. 标题 / 描述 / 占位文字 / 帮助
    /// 2. AXTitleUIElement 指向的那个标签的标题或文字（表单里「名字：[____]」的写法）
    /// 3. 往下两层内第一段静态文字（行 / 单元格的名字就在这里，见 textCandidates）
    /// 4. AXIdentifier（开发者起的名字，过滤掉 _NS:12、UUID 这类机器编号）
    /// 5. AXRoleDescription，只在带子角色时用（「关闭按钮」「全屏按钮」；普通按钮只会说「按钮」，没信息）
    static func resolveLabel(_ a: UIAXAttributes,
                             titleElement: UIAXAttributes?,
                             children: [UIAXAttributes]) -> String {
        let p = primaryLabel(a)
        if !p.isEmpty { return p }
        if let t = titleElement {
            let c = clean(t.title ?? (t.value as? String), limit: maxLabelLength)
            if !c.isEmpty { return c }
        }
        for child in children where child.role == "AXStaticText" || child.role == "AXTextField" {
            let c = clean((child.value as? String) ?? child.title, limit: maxLabelLength)
            if !c.isEmpty { return c }
        }
        if let id = a.identifier, isMeaningfulIdentifier(id) {
            return clean(id, limit: maxLabelLength)
        }
        if a.subrole != nil {
            let c = clean(a.roleDescription, limit: maxLabelLength)
            if !c.isEmpty { return c }
        }
        return ""
    }

    /// 机器生成的编号对模型没用，只会浪费 token
    static func isMeaningfulIdentifier(_ id: String) -> Bool {
        let s = id.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, s.count <= 40, !s.hasPrefix("_NS:") else { return false }
        guard s.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else { return false }
        // UUID / 长十六进制串
        let hexish = s.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdefABCDEF-").contains($0)
        }
        return !(hexish && s.count >= 12)
    }

    // MARK: - 值

    /// 给模型看的值：密码框永远 nil；文字压成一行截到 40 字；开关写 on/off
    static func displayValue(_ a: UIAXAttributes) -> String? {
        if isSecure(a) { return nil }
        let role = normalizedRole(a)
        switch a.value {
        case let s as String:
            let c = clean(s, limit: maxValueLength)
            return c.isEmpty ? nil : c
        case let n as NSNumber:
            if toggleRoles.contains(role) {
                switch n.intValue {
                case 0: return "off"
                case 1: return "on"
                default: return "mixed"
                }
            }
            if role == "AXSlider" || role == "AXIncrementor" {
                let d = n.doubleValue
                return d == d.rounded() ? String(Int(d)) : String(format: "%.2f", d)
            }
            return nil
        default:
            return nil
        }
    }

    /// 压成一行、去首尾空白、截断（按字符，不切坏 emoji）
    static func clean(_ s: String?, limit: Int) -> String {
        guard let s, !s.isEmpty else { return "" }
        let oneLine = s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return oneLine.count > limit ? String(oneLine.prefix(limit)) : oneLine
    }

    /// 动作的首选顺序。AXShowMenu 只在弹出 / 菜单按钮上算「主要动作」——
    /// 别的元素上它是右键菜单，当成点击会弹出一个用户没要的菜单
    static func primaryAction(role: String, actions: [String]) -> String? {
        if actions.contains("AXPress") { return "AXPress" }
        if actions.contains("AXConfirm") { return "AXConfirm" }
        if actions.contains("AXPick") { return "AXPick" }
        if ["AXPopUpButton", "AXMenuButton", "AXComboBox"].contains(role), actions.contains("AXShowMenu") {
            return "AXShowMenu"
        }
        return nil
    }
}
