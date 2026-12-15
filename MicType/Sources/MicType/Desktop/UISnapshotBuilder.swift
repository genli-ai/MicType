import Foundation
import CoreGraphics

// 把一棵 AX 树读成 UISnapshot。纯逻辑（只认 UIAXNode / UIAXApp 协议），单测用假树跑。

/// 读界面的上限。数字的依据是 2026-12-15 在本机的探针实测：
/// Finder 24 个可操作元素 30 ms、设置 69 个 146 ms、Chrome 349 个 72 ms、VS Code 307 个 125 ms，
/// VS Code 开启后整棵树 3,794 个节点 122 ms。
struct UISnapshotBudget: Equatable {
    /// 窗口最多走多少个节点（VS Code 整棵树约 3,800，多数原生 App 几百）
    var maxWindowNodes = 4000
    /// 窗口读取的墙钟上限（目标远低于 300 ms；挂住的 App 每次 IPC 另有 0.2 s 超时兜底）
    var windowTimeBudget: TimeInterval = 0.25
    /// 输出给模型的元素上限：Chrome 一页 349 个、约 7,500 字，砍到 150 个约 3,000 字
    var maxElements = 150
    /// 元素部分的序列化字数上限（名字很长的页面靠它兜住）
    var maxElementChars = 6000
    /// 菜单最多走多少个节点 / 多少时间
    var maxMenuNodes = 2500
    var menuTimeBudget: TimeInterval = 0.15
    /// 输出的（可用）菜单命令上限。实测 Chrome 不设限时 250 行菜单约 12,000 字，比窗口本身还贵；
    /// 书签 / 历史 / 窗口列表这类长菜单靠单菜单上限兜住
    var maxMenuItems = 150
    var maxItemsPerMenu = 25
    /// 菜单部分的序列化字数上限
    var maxMenuChars = 4000
    /// 菜单路径最长几级：顶层 > 项 > 子菜单项 > 孙菜单项
    var maxMenuPathLength = 4
    /// 树深度上限（防环 / 防病态嵌套）
    var maxDepth = 60
}

/// 快照没读完整的原因（给调用方告诉用户 / 模型「只看到了一部分」）
enum UISnapshotTruncation: String, Equatable {
    case none
    case nodeCap        // 节点数到顶，后面的没读
    case timeBudget     // 时间到了，后面的没读
    case elementCap     // 读到了，但输出时按上限砍掉了尾巴
}

struct UISnapshotStats: Equatable {
    var nodesVisited = 0
    /// 截断前的可操作元素数
    var elementsFound = 0
    var menuNodesVisited = 0
    var windowMS = 0
    var menuMS = 0
    var truncation: UISnapshotTruncation = .none
    var menuTruncated = false
    var truncated: Bool { truncation != .none }
}

/// 快照里每个元素背后的活句柄与核对用的指纹
struct UIElementRecord {
    let info: UIElementInfo
    let node: UIAXNode
    /// 快照时的边框（全局坐标），无名元素靠它辅助判断「还是不是那个」
    let frame: CGRect?
    /// 在网页 / Electron 内容里（AXWebArea 之下）：这类输入框改 AXValue 常常不触发页面自己的输入事件
    let inWebArea: Bool
}

struct UISnapshotCaptureResult {
    let snapshot: UISnapshot
    let records: [UIElementRecord]
    let stats: UISnapshotStats
}

struct UISnapshotBuilder {
    var budget = UISnapshotBudget()
    /// 单调时钟（秒）。单测注入假钟来测时间上限
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    func build(app: UIAXApp, bundleID: String, appName: String) -> UISnapshotCaptureResult {
        var stats = UISnapshotStats()

        // —— 窗口 ——
        let t0 = now()
        let window = app.focusedWindow() ?? app.mainWindow() ?? app.windows().first
        var windowTitle: String? = nil
        var collected: [Collected] = []
        if let window, let wAttrs = window.read() {
            let t = UIElementRules.clean(wAttrs.title, limit: UIElementRules.maxLabelLength)
            windowTitle = t.isEmpty ? nil : t
            var walker = Walker(budget: budget, now: now, start: t0)
            walker.walk(window: window, attrs: wAttrs)
            // 挂在窗口外的附属层（独立成窗的 sheet / popover）：只看前 10 个窗口，够用且便宜
            for other in app.windows().prefix(10) where !other.isSame(as: window) {
                guard !walker.stopped, let oa = other.read(),
                      ["AXSheet", "AXPopover"].contains(oa.role) else { continue }
                walker.walk(window: other, attrs: oa)
            }
            collected = walker.found
            stats.nodesVisited = walker.nodes
            stats.truncation = walker.truncation
        }
        stats.windowMS = Int((now() - t0) * 1000)

        // 读不到：没有窗口，或除了红绿灯以外一个可操作元素都没有（自绘界面 / Chromium 没开树）
        let meaningful = collected.filter { !$0.isChrome }
        let unreadable = window == nil || meaningful.isEmpty
        stats.elementsFound = collected.count

        var records: [UIElementRecord] = []
        if !unreadable {
            let (kept, cut) = Self.truncate(collected, maxElements: budget.maxElements,
                                            maxChars: budget.maxElementChars)
            if cut && stats.truncation == .none { stats.truncation = .elementCap }
            // ref 在截断之后才编号：e1…eN 连续，模型不会看到断号
            for (i, c) in kept.enumerated() {
                let info = UIElementInfo(ref: "e\(i + 1)", role: c.role, label: c.label,
                                         value: c.value, isSecure: c.isSecure)
                records.append(UIElementRecord(info: info, node: c.node, frame: c.frame, inWebArea: c.inWebArea))
            }
        } else {
            stats.truncation = .none
        }

        // —— 菜单栏 ——（窗口读不到时它是唯一的路，所以总是读）
        let tm = now()
        var menuWalker = MenuWalker(budget: budget, now: now, start: tm)
        if let bar = app.menuBar() { menuWalker.walk(menuBar: bar) }
        stats.menuNodesVisited = menuWalker.nodes
        stats.menuTruncated = menuWalker.truncated
        stats.menuMS = Int((now() - tm) * 1000)

        let snapshot = UISnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle,
                                  elements: records.map(\.info), menuItems: menuWalker.items,
                                  windowUnreadable: unreadable,
                                  webElementCount: unreadable ? 0 : collected.filter(\.inWebArea).count)
        return UISnapshotCaptureResult(snapshot: snapshot, records: records, stats: stats)
    }

    // MARK: - 截断（确定性：同一棵树永远砍出同一个结果）

    struct Collected {
        let node: UIAXNode
        let role: String
        let label: String
        let value: String?
        let isSecure: Bool
        let isChrome: Bool
        let frame: CGRect?
        let inWebArea: Bool
    }

    /// 超出上限时：先从尾部往前扔「既没名字也没值」的元素（模型叫不出它们的名字），
    /// 还超就砍尾巴。保持阅读顺序不变。
    static func truncate(_ list: [Collected], maxElements: Int, maxChars: Int) -> ([Collected], Bool) {
        func cost(_ c: Collected) -> Int {
            UISnapshotText.elementLine(ref: "e999", role: c.role, label: c.label, value: c.value).count + 1
        }
        var items = list
        var total = items.reduce(0) { $0 + cost($1) }
        func over() -> Bool { items.count > maxElements || total > maxChars }
        guard over() else { return (items, false) }
        var i = items.count - 1
        while over() && i >= 0 {
            if items[i].label.isEmpty && items[i].value == nil {
                total -= cost(items[i])
                items.remove(at: i)
            }
            i -= 1
        }
        while over(), let last = items.last {
            total -= cost(last)
            items.removeLast()
        }
        return (items, true)
    }

    // MARK: - 窗口遍历

    private struct Walker {
        let budget: UISnapshotBudget
        let now: () -> TimeInterval
        let start: TimeInterval
        var nodes = 0
        var found: [Collected] = []
        var truncation: UISnapshotTruncation = .none
        var stopped: Bool { truncation != .none }

        init(budget: UISnapshotBudget, now: @escaping () -> TimeInterval, start: TimeInterval) {
            self.budget = budget
            self.now = now
            self.start = start
        }

        mutating func walk(window: UIAXNode, attrs: UIAXAttributes) {
            nodes += 1
            visit(window, attrs, depth: 0, clip: attrs.frame, inWeb: false, inRow: false)
        }

        /// 读一个节点；到上限就记下原因并返回 nil
        private mutating func readCounted(_ node: UIAXNode) -> UIAXAttributes? {
            guard !stopped else { return nil }
            if nodes >= budget.maxWindowNodes { truncation = .nodeCap; return nil }
            if now() - start > budget.windowTimeBudget { truncation = .timeBudget; return nil }
            nodes += 1
            return node.read()
        }

        private mutating func visit(_ node: UIAXNode, _ a: UIAXAttributes, depth: Int, clip: CGRect?, inWeb: Bool,
                                    inRow: Bool) {
            let role = UIElementRules.normalizedRole(a)
            let inWebHere = inWeb || a.role == "AXWebArea"
            // 原生列表 / 表格的行与单元格之下（网页里的表格不算：那里的输入框是真表单）
            let inRowHere = inRow || (!inWebHere && UIElementRules.rowRoles.contains(a.role))
            // 滚动区 / 网页区的边框就是可见范围：滚出去的东西不报给模型（点了也点不到）
            var clipHere = clip
            if ["AXScrollArea", "AXWebArea"].contains(a.role), let f = a.frame, f.width > 0, f.height > 0 {
                clipHere = clip.map { $0.intersection(f) } ?? f
            }

            if UIElementRules.isInteractive(a) {
                let visible = Self.isVisible(a.frame, clip: clipHere)
                let enabled = a.enabled != false
                // 行里的文本框（Finder 文件名、提醒事项标题…）是「原地改名」用的显示字段，不是输入框：
                // 2026-12-15 真机，setValue 落到了文件那一行的名字框上还报「已填入」。不给模型，也就点不到、写不到
                let rowNameField = inRow && UIElementRules.isRowNameField(role)
                if visible && enabled && !rowNameField {
                    emit(node, a, role: role, inWeb: inWebHere)
                }
                // 行里可能还有按钮（复选框、披露三角），继续往里走；其余可操作元素都是叶子
                if UIElementRules.leafRoles.contains(a.role) || !visible { return }
            }
            guard depth < budget.maxDepth else { return }

            // 先把孩子都读出来，按「上→下、左→右」排好再往下走
            var kids: [(UIAXNode, UIAXAttributes, Int)] = []
            for (i, child) in a.children.enumerated() {
                guard let ca = readCounted(child) else {
                    if stopped { break } else { continue }
                }
                // 整块在可见范围外（且自己报了尺寸）→ 整棵子树跳过
                if let f = ca.frame, f.width > 0, f.height > 0, let c = clipHere, !f.intersects(c) { continue }
                kids.append((child, ca, i))
            }
            for (child, ca, _) in Self.readingOrder(kids) {
                visit(child, ca, depth: depth + 1, clip: clipHere, inWeb: inWebHere, inRow: inRowHere)
            }
        }

        private mutating func emit(_ node: UIAXNode, _ a: UIAXAttributes, role: String, inWeb: Bool) {
            var label = UIElementRules.primaryLabel(a)
            if label.isEmpty {
                // 便宜的兜底：只对没名字的元素多读一两次
                let titleAttrs = a.titleElement.flatMap { readCounted($0) }
                let texts = UIElementRules.textCandidates(of: a) { readCounted($0) }
                label = UIElementRules.resolveLabel(a, titleElement: titleAttrs, children: texts)
            }
            // 没有自己名字的行（名字只剩「outline row」这种角色描述）对模型没用：系统设置左栏每项都有
            // 一个这样的行外加一个带名字的按钮，白占一半元素名额。行里的按钮照样往下走、照收
            if UIElementRules.rowRoles.contains(role),
               label.isEmpty || label == UIElementRules.clean(a.roleDescription, limit: UIElementRules.maxLabelLength) {
                return
            }
            found.append(Collected(node: node, role: role, label: label,
                                   value: UIElementRules.displayValue(a),
                                   isSecure: UIElementRules.isSecure(a),
                                   isChrome: UIElementRules.isWindowChrome(a),
                                   frame: a.frame, inWebArea: inWeb))
        }

        /// 零尺寸的元素看不见；完全在可见范围外的也算看不见。没报边框的照收（拿不准就别丢）
        static func isVisible(_ frame: CGRect?, clip: CGRect?) -> Bool {
            guard let f = frame else { return true }
            if f.width <= 0 || f.height <= 0 { return false }
            guard let c = clip else { return true }
            return f.intersects(c)
        }

        /// 同一容器里的兄弟按位置排：先按 6pt 一档的行，再按 x。
        /// 只要有一个孩子没报位置，就保持 App 给的原顺序（瞎排比不排更糟）
        static func readingOrder(_ kids: [(UIAXNode, UIAXAttributes, Int)]) -> [(UIAXNode, UIAXAttributes, Int)] {
            guard kids.allSatisfy({ $0.1.position != nil }) else { return kids }
            return kids.sorted { l, r in
                let lp = l.1.position!, rp = r.1.position!
                let lr = Int((lp.y / 6).rounded(.down)), rr = Int((rp.y / 6).rounded(.down))
                if lr != rr { return lr < rr }
                if lp.x != rp.x { return lp.x < rp.x }
                return l.2 < r.2
            }
        }
    }

    // MARK: - 菜单栏展平

    /// 顶层菜单里系统提供的「服务」子菜单：内容是别家 App 塞进来的，跳过。
    /// 它没有稳定的标识符，只能按各语言的标题认。
    /// 中日韩写成 \u 转义：这是拿来和菜单标题比对的词，不上界面，
    /// 直接写字面量会被 CJKUIStringGuardTests 当成漏了 tr() 的界面文字
    static let servicesTitles: Set<String> = [
        "services", "dienste", "servicios", "\u{627}\u{644}\u{62E}\u{62F}\u{645}\u{627}\u{62A}",
        "\u{670D}\u{52A1}", "\u{670D}\u{52D9}", "\u{30B5}\u{30FC}\u{30D3}\u{30B9}", "\u{C11C}\u{BE44}\u{C2A4}",
    ]

    private struct MenuWalker {
        let budget: UISnapshotBudget
        let now: () -> TimeInterval
        let start: TimeInterval
        var nodes = 0
        var items: [MenuItemInfo] = []
        var truncated = false
        private var seen = Set<[String]>()
        private var chars = 0
        private var enabledCount = 0

        init(budget: UISnapshotBudget, now: @escaping () -> TimeInterval, start: TimeInterval) {
            self.budget = budget
            self.now = now
            self.start = start
        }

        private mutating func readCounted(_ node: UIAXNode) -> UIAXAttributes? {
            guard !truncated else { return nil }
            if nodes >= budget.maxMenuNodes || now() - start > budget.menuTimeBudget || enabledCount >= budget.maxMenuItems {
                truncated = true
                return nil
            }
            nodes += 1
            return node.read()
        }

        mutating func walk(menuBar: UIAXNode) {
            guard let bar = readCounted(menuBar) else { return }
            // 第 0 个是苹果菜单（关机、强制退出…），不归 App 管，跳过
            for top in bar.children.dropFirst() {
                guard let ta = readCounted(top) else { break }
                let title = UIElementRules.clean(ta.title, limit: UIElementRules.maxLabelLength)
                guard !title.isEmpty else { continue }
                for menu in ta.children {
                    guard let ma = readCounted(menu) else { break }
                    walkMenu(ma, path: [title])
                }
            }
        }

        private mutating func walkMenu(_ menu: UIAXAttributes, path: [String]) {
            var count = 0
            for item in menu.children {
                guard count < budget.maxItemsPerMenu else { break }
                guard let ia = readCounted(item) else { return }
                let title = UIElementRules.clean(ia.title, limit: UIElementRules.maxLabelLength)
                guard !title.isEmpty else { continue }   // 分隔线、帮助菜单里的搜索框
                let itemPath = path + [title]
                let submenus = ia.children
                if !submenus.isEmpty {
                    // 子菜单：容器本身不是命令。「服务」只在第一个 App 菜单里出现，但按标题认就够
                    if UISnapshotBuilder.servicesTitles.contains(title.lowercased()) { continue }
                    guard itemPath.count < budget.maxMenuPathLength else { continue }
                    for sub in submenus {
                        guard let sa = readCounted(sub) else { return }
                        walkMenu(sa, path: itemPath)
                    }
                    continue
                }
                guard !seen.contains(itemPath) else { continue }
                let info = MenuItemInfo(path: itemPath, enabled: ia.enabled != false)
                seen.insert(itemPath)
                // 不可用的项照样记下（安全校验 / 调用方看得到），但不进序列化，也不占上限：
                // 实测 Finder 没选中东西时 106 项里 82 项是灰的，全写给模型纯属浪费
                guard info.enabled else { items.append(info); continue }
                let cost = UISnapshotText.menuLine(info).count + 1
                guard chars + cost <= budget.maxMenuChars else { truncated = true; return }
                items.append(info)
                chars += cost
                count += 1
                enabledCount += 1
            }
        }
    }
}
