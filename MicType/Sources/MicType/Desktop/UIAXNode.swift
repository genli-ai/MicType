import AppKit
import ApplicationServices

// 桌面操作 · 界面读取与操作（UIAccess）的最底层：把辅助功能 API 收进两个小协议。
// 为什么要协议：快照、ref 记账、过期判定、执行器全部要能在单测里对着一棵假树跑，
// 单测绝不能去按真 App 的按钮。真实现（LiveAXNode / LiveAXApp）只做薄薄一层翻译。

/// 一个节点一次读回来的属性（真实现用 AXUIElementCopyMultipleAttributeValues，一个节点一次 IPC）
struct UIAXAttributes {
    var role: String
    var subrole: String? = nil
    var title: String? = nil
    var description: String? = nil
    var placeholder: String? = nil
    var help: String? = nil
    /// 原样的值：String / NSNumber / Bool / 其他（AXValue 区间等，序列化时丢掉）
    var value: Any? = nil
    var identifier: String? = nil
    var roleDescription: String? = nil
    var enabled: Bool? = nil
    var focused: Bool? = nil
    /// 全局坐标，左上角为原点（与 CGEvent 同一套坐标）
    var position: CGPoint? = nil
    var size: CGSize? = nil
    var children: [UIAXNode] = []
    var titleElement: UIAXNode? = nil

    var frame: CGRect? {
        guard let p = position, let s = size else { return nil }
        return CGRect(origin: p, size: s)
    }
}

/// 执行 AX 动作的结果。cannotComplete 单独拎出来：按钮弹出模态框时，
/// 目标 App 要等模态框结束才回 AXPress，调用方会先超时拿到这个错——动作其实已经做了。
enum UIAXActionResult: Equatable {
    case success
    case cannotComplete
    case failed
}

protocol UIAXNode: AnyObject {
    /// nil = 元素已失效（被销毁 / App 挂住超时）
    func read() -> UIAXAttributes?
    func actionNames() -> [String]
    func perform(_ action: String) -> UIAXActionResult
    func setFocused() -> Bool
    /// kAXValueAttribute 是否可写
    func canSetValue() -> Bool
    func setStringValue(_ text: String) -> Bool
    /// 把选区设成全部文字（替换原有内容前用）
    func selectAllText() -> Bool
    func parent() -> UIAXNode?
    /// 是不是同一个界面对象（真实现走 CFEqual）
    func isSame(as other: UIAXNode) -> Bool
}

protocol UIAXApp: AnyObject {
    var pid: pid_t { get }
    func focusedWindow() -> UIAXNode?
    func mainWindow() -> UIAXNode?
    func windows() -> [UIAXNode]
    func menuBar() -> UIAXNode?
    /// 屏幕某一点上最上层的元素（模拟点击前核对用；可能属于别的 App）
    func element(at point: CGPoint) -> UIAXNode?
}

// MARK: - 真实现

final class LiveAXNode: UIAXNode {
    let element: AXUIElement

    init(_ element: AXUIElement, timeout: Float) {
        self.element = element
        // 每个元素都设：systemWide / app 上设的值不保证被子元素继承（与 SelectionReader 同理）
        _ = AXUIElementSetMessagingTimeout(element, timeout)
        self.timeout = timeout
    }
    private let timeout: Float

    private static let attributeNames: [String] = [
        "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXPlaceholderValue", "AXHelp",
        "AXValue", "AXIdentifier", "AXRoleDescription", "AXEnabled", "AXFocused",
        "AXPosition", "AXSize", "AXChildren", "AXTitleUIElement",
    ]

    func read() -> UIAXAttributes? {
        var out: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element, Self.attributeNames as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &out)
        guard err == .success, let raw = out as? [AnyObject], raw.count == Self.attributeNames.count else {
            return nil
        }
        let v: [AnyObject?] = raw.map { Self.isAXError($0) ? nil : $0 }
        guard let role = v[0] as? String else { return nil }
        var a = UIAXAttributes(role: role)
        a.subrole = v[1] as? String
        a.title = v[2] as? String
        a.description = v[3] as? String
        a.placeholder = v[4] as? String
        a.help = v[5] as? String
        a.value = v[6]
        a.identifier = v[7] as? String
        a.roleDescription = v[8] as? String
        a.enabled = (v[9] as? NSNumber)?.boolValue
        a.focused = (v[10] as? NSNumber)?.boolValue
        a.position = Self.point(v[11])
        a.size = Self.size(v[12])
        if let kids = v[13] as? [AXUIElement] {
            a.children = kids.map { LiveAXNode($0, timeout: timeout) }
        }
        if let t = v[14], CFGetTypeID(t) == AXUIElementGetTypeID() {
            a.titleElement = LiveAXNode(t as! AXUIElement, timeout: timeout)
        }
        return a
    }

    func actionNames() -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    func perform(_ action: String) -> UIAXActionResult {
        switch AXUIElementPerformAction(element, action as CFString) {
        case .success: return .success
        case .cannotComplete: return .cannotComplete
        default: return .failed
        }
    }

    func setFocused() -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    func canSetValue() -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    func setStringValue(_ text: String) -> Bool {
        AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString) == .success
    }

    func selectAllText() -> Bool {
        var count: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) == .success,
              let n = (count as? NSNumber)?.intValue else { return false }
        var range = CFRange(location: 0, length: n)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    func parent() -> UIAXNode? {
        var p: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &p) == .success,
              let p, CFGetTypeID(p) == AXUIElementGetTypeID() else { return nil }
        return LiveAXNode(p as! AXUIElement, timeout: timeout)
    }

    func isSame(as other: UIAXNode) -> Bool {
        guard let o = other as? LiveAXNode else { return false }
        return CFEqual(element, o.element)
    }

    private static func isAXError(_ v: AnyObject) -> Bool {
        CFGetTypeID(v) == AXValueGetTypeID() && AXValueGetType(v as! AXValue) == .axError
    }

    private static func point(_ v: AnyObject?) -> CGPoint? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    private static func size(_ v: AnyObject?) -> CGSize? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
}

final class LiveAXApp: UIAXApp {
    let pid: pid_t
    let element: AXUIElement
    private let timeout: Float

    init(pid: pid_t, timeout: Float) {
        self.pid = pid
        self.timeout = timeout
        element = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(element, timeout)
    }

    private func node(_ attribute: String) -> UIAXNode? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return LiveAXNode(v as! AXUIElement, timeout: timeout)
    }

    func focusedWindow() -> UIAXNode? { node(kAXFocusedWindowAttribute) }
    func mainWindow() -> UIAXNode? { node(kAXMainWindowAttribute) }
    func menuBar() -> UIAXNode? { node(kAXMenuBarAttribute) }

    func windows() -> [UIAXNode] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &v) == .success,
              let list = v as? [AXUIElement] else { return [] }
        return list.map { LiveAXNode($0, timeout: timeout) }
    }

    func element(at point: CGPoint) -> UIAXNode? {
        var hit: AXUIElement?
        // 用系统级元素做命中测试：拿到的是这一点上**最上层**的元素，不管属于哪个 App。
        // 这样被别的窗口 / 悬浮层挡住时，命中结果就不是目标，点击会被拦下
        let systemWide = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(systemWide, timeout)
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success,
              let hit else { return nil }
        return LiveAXNode(hit, timeout: timeout)
    }
}
