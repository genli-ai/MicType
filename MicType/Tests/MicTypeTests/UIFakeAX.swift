import Foundation
import CoreGraphics
@testable import MicType

// 假的辅助功能树：快照、ref、过期判定、执行器全部对着它跑，单测不碰任何真 App。

final class FakeAXNode: UIAXNode {
    var attrs: UIAXAttributes
    var kids: [FakeAXNode] = [] {
        didSet { for k in kids { k.parentNode = self } }
    }
    weak var parentNode: FakeAXNode?
    var titleNode: FakeAXNode?
    /// false = 元素已经不在了（read 返回 nil）
    var alive = true
    var actions: [String] = []
    var actionResult: UIAXActionResult = .success
    var performed: [String] = []
    var focusAccepted = true
    var valueSettable = true
    /// false = App 接受写值调用但不改（网页 / Electron 常见）
    var valueSticks = true
    var selectAllAccepted = true
    var setValueCalls: [String] = []
    var readCount = 0

    init(_ role: String, title: String? = nil, subrole: String? = nil,
         frame: CGRect? = CGRect(x: 0, y: 0, width: 40, height: 20), _ kids: [FakeAXNode] = []) {
        attrs = UIAXAttributes(role: role)
        attrs.subrole = subrole
        attrs.title = title
        if let frame { attrs.position = frame.origin; attrs.size = frame.size }
        self.kids = kids
        for k in kids { k.parentNode = self }
    }

    func read() -> UIAXAttributes? {
        readCount += 1
        guard alive else { return nil }
        if pendingFocusReads > 0 {
            pendingFocusReads -= 1
            if pendingFocusReads == 0 { attrs.focused = true }
        }
        var a = attrs
        a.children = kids
        a.titleElement = titleNode
        return a
    }

    func actionNames() -> [String] { actions }

    /// 动作执行时对树做什么（模拟「点了之后页面变了」）
    var onPerform: ((String) -> Void)?

    func perform(_ action: String) -> UIAXActionResult {
        performed.append(action)
        onPerform?(action)
        return actionResult
    }

    /// >0 = 设焦点后要再读这么多次才报 focused（Chrome 网页框异步更新焦点）
    var focusLagReads = 0

    func setFocused() -> Bool {
        if focusAccepted {
            if focusLagReads > 0 { pendingFocusReads = focusLagReads } else { attrs.focused = true }
        }
        return focusAccepted
    }
    private var pendingFocusReads = 0

    func canSetValue() -> Bool { valueSettable }

    func setStringValue(_ text: String) -> Bool {
        setValueCalls.append(text)
        if valueSticks { attrs.value = text }
        return true
    }

    func selectAllText() -> Bool { selectAllAccepted }

    func parent() -> UIAXNode? { parentNode }

    func isSame(as other: UIAXNode) -> Bool { other === self }
}

final class FakeAXApp: UIAXApp {
    let pid: pid_t
    var focused: FakeAXNode?
    var allWindows: [FakeAXNode] = []
    var bar: FakeAXNode?
    /// 命中测试返回什么（nil = 用 hitResolver）
    var hit: FakeAXNode?

    init(pid: pid_t = 4242, window: FakeAXNode?, menuBar: FakeAXNode? = nil) {
        self.pid = pid
        focused = window
        allWindows = window.map { [$0] } ?? []
        bar = menuBar
    }

    func focusedWindow() -> UIAXNode? { focused }
    func mainWindow() -> UIAXNode? { nil }
    func windows() -> [UIAXNode] { allWindows }
    func menuBar() -> UIAXNode? { bar }
    func element(at point: CGPoint) -> UIAXNode? { hit }
}

final class FakeActionEnv: UIActionEnvironment {
    var frontmost: pid_t? = 4242
    var clicks: [CGPoint] = []
    var shortcuts: [String] = []
    var pastes: [String] = []
    var postResult = true
    /// 粘贴时对目标做什么（模拟「粘贴成功」）
    var onPaste: ((String) -> Void)?

    func frontmostPID() -> pid_t? { frontmost }
    var hovers: [CGPoint] = []
    /// 事件顺序（"hover" / "click"）
    var mouseLog: [String] = []
    func hover(at point: CGPoint) { hovers.append(point); mouseLog.append("hover") }
    var onClick: ((CGPoint) -> Void)?
    func click(at point: CGPoint) { clicks.append(point); mouseLog.append("click"); onClick?(point) }
    func post(_ shortcut: UIShortcut) -> Bool {
        shortcuts.append(shortcut.canonical)
        return postResult
    }
    func paste(_ text: String, bundleID: String, completion: @escaping () -> Void) {
        pastes.append(text)
        onPaste?(text)
        completion()
    }
    func after(_ seconds: Double, _ block: @escaping () -> Void) { block() }
}

// MARK: - 造树的小工具

enum FakeTree {
    static func button(_ title: String?, x: CGFloat = 0, y: CGFloat = 0) -> FakeAXNode {
        let b = FakeAXNode("AXButton", title: title, frame: CGRect(x: x, y: y, width: 40, height: 20))
        b.actions = ["AXPress"]
        return b
    }

    static func window(_ kids: [FakeAXNode], title: String = "Doc") -> FakeAXNode {
        FakeAXNode("AXWindow", title: title, frame: CGRect(x: 0, y: 0, width: 1000, height: 800), kids)
    }

    /// 菜单栏：第 0 个是苹果菜单
    static func menuBar(_ menus: [(String, [FakeAXNode])]) -> FakeAXNode {
        let apple = FakeAXNode("AXMenuBarItem", title: "Apple", frame: nil,
                               [FakeAXNode("AXMenu", frame: nil, [menuItem("About This Mac")])])
        let tops = menus.map { (title, items) in
            FakeAXNode("AXMenuBarItem", title: title, frame: nil, [FakeAXNode("AXMenu", frame: nil, items)])
        }
        return FakeAXNode("AXMenuBar", frame: nil, [apple] + tops)
    }

    static func menuItem(_ title: String, enabled: Bool = true, submenu: [FakeAXNode]? = nil) -> FakeAXNode {
        let item = FakeAXNode("AXMenuItem", title: title, frame: nil)
        item.attrs.enabled = enabled
        item.actions = ["AXPress"]
        if let submenu { item.kids = [FakeAXNode("AXMenu", frame: nil, submenu)] }
        return item
    }

    static func session(_ app: FakeAXApp, reader: UISnapshotReader = UISnapshotReader(),
                        budget: UISnapshotBudget? = nil) -> UIAccessSession {
        reader.makeSession(app: app, pid: app.pid, bundleID: "com.example.fake", appName: "Fake", budget: budget)
    }
}
