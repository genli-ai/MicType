import XCTest
@testable import MicType

/// 界面快照：哪些元素收、名字怎么取、密码框、截断、阅读顺序、读不到的判定、菜单展平、序列化格式。
/// 全部对着假树跑（UIFakeAX.swift），不碰真 App。
final class UISnapshotTests: XCTestCase {

    private func build(_ window: FakeAXNode?, menuBar: FakeAXNode? = nil,
                       budget: UISnapshotBudget = UISnapshotBudget(),
                       now: (() -> TimeInterval)? = nil) -> UISnapshotCaptureResult {
        var b = UISnapshotBuilder()
        b.budget = budget
        if let now { b.now = now }
        return b.build(app: FakeAXApp(window: window, menuBar: menuBar), bundleID: "com.example.fake", appName: "Fake")
    }

    // MARK: - 角色过滤

    /// 2026-12-15 Finder 真机：列表视图的每一行里，文件名是一个 AXTextField（原地改名用）。
    /// setValue 落到它上面还回读成功、报「已填入」——行里的文本框一律不收；行用文件名命名
    func testFinderListRowNameFieldsAreNotTextTargets() {
        func fileRow(_ name: String, date: String, y: CGFloat) -> FakeAXNode {
            let nameField = FakeAXNode("AXTextField", frame: CGRect(x: 30, y: y, width: 200, height: 18))
            nameField.attrs.value = name
            let dateText = FakeAXNode("AXStaticText", frame: CGRect(x: 300, y: y, width: 120, height: 18))
            dateText.attrs.value = date
            return FakeAXNode("AXRow", frame: CGRect(x: 0, y: y, width: 700, height: 20), [
                FakeAXNode("AXCell", frame: CGRect(x: 0, y: y, width: 280, height: 20), [
                    FakeAXNode("AXImage", frame: CGRect(x: 8, y: y, width: 16, height: 16)), nameField]),
                FakeAXNode("AXCell", frame: CGRect(x: 290, y: y, width: 140, height: 20), [dateText]),
            ])
        }
        let search = FakeAXNode("AXTextField", subrole: "AXSearchField", frame: CGRect(x: 700, y: 10, width: 200, height: 22))
        search.attrs.description = "search text field"
        let outline = FakeAXNode("AXOutline", frame: CGRect(x: 0, y: 100, width: 800, height: 400), [
            fileRow("readme-test.txt", date: "Today at 17:48", y: 110),
            fileRow("untitled folder", date: "Today at 17:49", y: 132),
        ])
        let window = FakeTree.window([search, FakeAXNode("AXScrollArea", frame: CGRect(x: 0, y: 100, width: 800, height: 400), [outline])])
        let r = build(window)
        XCTAssertEqual(r.snapshot.elements.map(\.role), ["AXSearchField", "AXRow", "AXRow"])
        XCTAssertEqual(r.snapshot.elements.map(\.label), ["search text field", "readme-test.txt", "untitled folder"])
        // 网页里表格行中的输入框照收（那是真表单）
        let webField = FakeAXNode("AXTextField", title: "Qty", frame: CGRect(x: 10, y: 210, width: 80, height: 20))
        let web = FakeAXNode("AXWebArea", frame: CGRect(x: 0, y: 200, width: 800, height: 300), [
            FakeAXNode("AXRow", frame: CGRect(x: 0, y: 205, width: 800, height: 30), [
                FakeAXNode("AXCell", frame: CGRect(x: 0, y: 205, width: 200, height: 30), [webField])])])
        let webElements = build(FakeTree.window([web])).snapshot.elements
        XCTAssertTrue(webElements.contains { $0.role == "AXTextField" && $0.label == "Qty" })
    }

    func testOnlyInteractiveRolesAreCollected() {
        let row = FakeAXNode("AXRow", frame: CGRect(x: 0, y: 300, width: 200, height: 20),
                             [FakeAXNode("AXCell", frame: CGRect(x: 0, y: 300, width: 200, height: 20),
                                         [FakeAXNode("AXStaticText", frame: CGRect(x: 0, y: 300, width: 50, height: 20))])])
        row.kids[0].kids[0].attrs.value = "Downloads"
        let window = FakeTree.window([
            FakeTree.button("OK", y: 10),
            FakeAXNode("AXStaticText", title: "Hello", frame: CGRect(x: 0, y: 40, width: 50, height: 20)),
            FakeAXNode("AXGroup", frame: CGRect(x: 0, y: 80, width: 300, height: 100), [
                FakeAXNode("AXTextField", title: "Name", frame: CGRect(x: 0, y: 90, width: 100, height: 20)),
                FakeAXNode("AXImage", title: "Logo", frame: CGRect(x: 0, y: 120, width: 20, height: 20)),
            ]),
            FakeAXNode("AXCheckBox", title: "Wrap", frame: CGRect(x: 0, y: 200, width: 50, height: 20)),
            FakeAXNode("AXMenuItem", title: "Stray", frame: CGRect(x: 0, y: 250, width: 50, height: 20)),
            row,
        ])
        let r = build(window)
        XCTAssertEqual(r.snapshot.elements.map(\.role), ["AXButton", "AXTextField", "AXCheckBox", "AXRow"])
        XCTAssertEqual(r.snapshot.elements.map(\.label), ["OK", "Name", "Wrap", "Downloads"])
        XCTAssertEqual(r.snapshot.elements.map(\.ref), ["e1", "e2", "e3", "e4"])
        XCTAssertFalse(r.snapshot.windowUnreadable)
        XCTAssertEqual(r.snapshot.windowTitle, "Doc")
    }

    func testHiddenDisabledAndScrolledOutElementsAreSkipped() {
        let zero = FakeTree.button("Zero")
        zero.attrs.size = .zero
        let disabled = FakeTree.button("Disabled", y: 30)
        disabled.attrs.enabled = false
        // 滚动区只露出 y 100–200；里面 y=500 的按钮滚出去了
        let scroll = FakeAXNode("AXScrollArea", frame: CGRect(x: 0, y: 100, width: 300, height: 100), [
            FakeTree.button("Visible", y: 120),
            FakeTree.button("Scrolled", y: 500),
        ])
        let r = build(FakeTree.window([zero, disabled, scroll, FakeTree.button("Plain", y: 60)]))
        XCTAssertEqual(r.snapshot.elements.map(\.label), ["Plain", "Visible"])
    }

    // MARK: - 名字的取法

    func testLabelPrimaryOrder() {
        var a = UIAXAttributes(role: "AXButton")
        a.help = "help"
        XCTAssertEqual(UIElementRules.primaryLabel(a), "help")
        a.placeholder = "placeholder"
        XCTAssertEqual(UIElementRules.primaryLabel(a), "placeholder")
        a.description = "desc"
        XCTAssertEqual(UIElementRules.primaryLabel(a), "desc")
        a.title = "  Title\nline  "
        XCTAssertEqual(UIElementRules.primaryLabel(a), "Title line")
    }

    func testLabelFallbackOrder() {
        var a = UIAXAttributes(role: "AXButton", subrole: "AXCloseButton")
        a.identifier = "SidebarToggle"
        a.roleDescription = "close button"
        var titleEl = UIAXAttributes(role: "AXStaticText")
        titleEl.value = "Email:"
        var child = UIAXAttributes(role: "AXStaticText")
        child.value = "Child text"

        XCTAssertEqual(UIElementRules.resolveLabel(a, titleElement: titleEl, children: [child]), "Email:")
        XCTAssertEqual(UIElementRules.resolveLabel(a, titleElement: nil, children: [child]), "Child text")
        XCTAssertEqual(UIElementRules.resolveLabel(a, titleElement: nil, children: []), "SidebarToggle")
        a.identifier = "_NS:123"
        XCTAssertEqual(UIElementRules.resolveLabel(a, titleElement: nil, children: []), "close button")
        a.subrole = nil
        XCTAssertEqual(UIElementRules.resolveLabel(a, titleElement: nil, children: []), "",
                       "普通按钮的角色描述只会说「按钮」，不拿来当名字")
    }

    func testIdentifierFilter() {
        XCTAssertTrue(UIElementRules.isMeaningfulIdentifier("exportButton"))
        XCTAssertFalse(UIElementRules.isMeaningfulIdentifier("_NS:42"))
        XCTAssertFalse(UIElementRules.isMeaningfulIdentifier("12345"))
        XCTAssertFalse(UIElementRules.isMeaningfulIdentifier("3F2504E0-4F89-11D3-9A0C-0305E82C3301"))
        XCTAssertFalse(UIElementRules.isMeaningfulIdentifier(""))
    }

    func testUnlabeledElementUsesTitleElementInTree() {
        let label = FakeAXNode("AXStaticText", frame: CGRect(x: 0, y: 10, width: 40, height: 20))
        label.attrs.value = "Server"
        let field = FakeAXNode("AXTextField", frame: CGRect(x: 50, y: 10, width: 100, height: 20))
        field.titleNode = label
        let r = build(FakeTree.window([label, field]))
        XCTAssertEqual(r.snapshot.elements.map(\.label), ["Server"])
    }

    // MARK: - 密码框

    func testSecureFieldIsFlaggedAndValueNeverPresent() {
        let pw = FakeAXNode("AXTextField", title: "Password", subrole: "AXSecureTextField",
                            frame: CGRect(x: 0, y: 10, width: 100, height: 20))
        pw.attrs.value = "hunter2"
        let legacy = FakeAXNode("AXSecureTextField", title: "PIN", frame: CGRect(x: 0, y: 40, width: 100, height: 20))
        legacy.attrs.value = "1234"
        let r = build(FakeTree.window([pw, legacy]))
        XCTAssertEqual(r.snapshot.elements.count, 2)
        for e in r.snapshot.elements {
            XCTAssertTrue(e.isSecure)
            XCTAssertEqual(e.role, "AXSecureTextField")
            XCTAssertNil(e.value)
        }
        let text = UISnapshotText.serialize(r.snapshot, stats: r.stats)
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertFalse(text.contains("1234"))
        XCTAssertTrue(text.contains("e1 secure \"Password\""))
    }

    func testValuesAreTruncatedAndToggled() {
        let field = FakeAXNode("AXTextField", title: "Body", frame: CGRect(x: 0, y: 10, width: 100, height: 20))
        field.attrs.value = String(repeating: "x", count: 100) + "\nmore"
        let cb = FakeAXNode("AXCheckBox", title: "Bold", frame: CGRect(x: 0, y: 40, width: 100, height: 20))
        cb.attrs.value = NSNumber(value: 1)
        let slider = FakeAXNode("AXSlider", title: "Volume", frame: CGRect(x: 0, y: 70, width: 100, height: 20))
        slider.attrs.value = NSNumber(value: 42.0)
        let r = build(FakeTree.window([field, cb, slider]))
        XCTAssertEqual(r.snapshot.elements[0].value?.count, 40)
        XCTAssertEqual(r.snapshot.elements[1].value, "on")
        XCTAssertEqual(r.snapshot.elements[2].value, "42")
    }

    // MARK: - 截断

    private func manyButtons(_ n: Int, labeled: (Int) -> Bool = { _ in true }) -> FakeAXNode {
        FakeTree.window((0..<n).map { i in
            FakeTree.button(labeled(i) ? "B\(i)" : nil, x: 0, y: CGFloat(i) * 2)
        })
    }

    func testElementCapIsDeterministicAndFlagged() {
        var budget = UISnapshotBudget()
        budget.maxElements = 150
        budget.maxWindowNodes = 10_000
        let r1 = build(manyButtons(349), budget: budget)
        let r2 = build(manyButtons(349), budget: budget)
        XCTAssertEqual(r1.snapshot.elements.count, 150)
        XCTAssertEqual(r1.snapshot.elements, r2.snapshot.elements)
        XCTAssertEqual(r1.stats.truncation, .elementCap)
        XCTAssertEqual(r1.stats.elementsFound, 349)
        XCTAssertEqual(r1.snapshot.elements.last?.ref, "e150")
        XCTAssertEqual(r1.snapshot.elements.first?.label, "B0")
        XCTAssertEqual(r1.snapshot.elements.last?.label, "B149")
        XCTAssertTrue(UISnapshotText.serialize(r1.snapshot, stats: r1.stats).contains("note: showing 150 of 349 elements"))
    }

    func testUnlabeledElementsAreDroppedFirst() {
        var budget = UISnapshotBudget()
        budget.maxElements = 6
        // 10 个按钮，奇数号没名字：先扔无名的，再砍尾巴
        let r = build(manyButtons(10, labeled: { $0 % 2 == 0 }), budget: budget)
        XCTAssertEqual(r.snapshot.elements.map(\.label), ["B0", "", "B2", "B4", "B6", "B8"])
    }

    func testCharacterCapTruncates() {
        var budget = UISnapshotBudget()
        budget.maxElementChars = 200
        let window = FakeTree.window((0..<20).map { FakeTree.button(String(repeating: "L", count: 60) + "\($0)", y: CGFloat($0) * 2) })
        let r = build(window, budget: budget)
        let chars = r.snapshot.elements.reduce(0) {
            $0 + UISnapshotText.elementLine(ref: "e999", role: $1.role, label: $1.label, value: $1.value).count + 1
        }
        XCTAssertLessThanOrEqual(chars, 200)
        XCTAssertGreaterThan(r.snapshot.elements.count, 0)
        XCTAssertEqual(r.stats.truncation, .elementCap)
    }

    func testNodeCapStopsTheWalk() {
        var budget = UISnapshotBudget()
        budget.maxWindowNodes = 11   // 窗口本身 + 10 个孩子
        let r = build(manyButtons(50), budget: budget)
        XCTAssertEqual(r.stats.truncation, .nodeCap)
        XCTAssertEqual(r.snapshot.elements.count, 10)
        XCTAssertTrue(UISnapshotText.serialize(r.snapshot, stats: r.stats).contains("partly read"))
    }

    func testTimeBudgetStopsTheWalk() {
        var budget = UISnapshotBudget()
        budget.windowTimeBudget = 0.25
        var t: TimeInterval = 0
        // 每问一次钟就过去 10 ms
        let r = build(manyButtons(100), budget: budget, now: { t += 0.01; return t })
        XCTAssertEqual(r.stats.truncation, .timeBudget)
        XCTAssertLessThan(r.snapshot.elements.count, 100)
        XCTAssertGreaterThan(r.snapshot.elements.count, 0)
    }

    // MARK: - 阅读顺序

    func testSiblingsAreSortedTopToBottomLeftToRight() {
        let window = FakeTree.window([
            FakeTree.button("C", x: 0, y: 100),
            FakeTree.button("B", x: 200, y: 10),
            FakeTree.button("A", x: 0, y: 7),   // 与 B 同一行（6pt 一档内）
        ])
        XCTAssertEqual(build(window).snapshot.elements.map(\.label), ["A", "B", "C"])
    }

    func testOrderKeptWhenAPositionIsMissing() {
        let noPos = FakeAXNode("AXButton", title: "NoPos", frame: nil)
        let window = FakeTree.window([FakeTree.button("Low", y: 300), noPos, FakeTree.button("High", y: 10)])
        XCTAssertEqual(build(window).snapshot.elements.map(\.label), ["Low", "NoPos", "High"])
    }

    // MARK: - 读不到

    func testNoWindowIsUnreadable() {
        let r = build(nil, menuBar: FakeTree.menuBar([("Controls", [FakeTree.menuItem("Play")])]))
        XCTAssertTrue(r.snapshot.windowUnreadable)
        XCTAssertTrue(r.snapshot.elements.isEmpty)
        XCTAssertEqual(r.snapshot.menuItems, [MenuItemInfo(path: ["Controls", "Play"], enabled: true)])
    }

    func testOnlyTrafficLightsIsUnreadable() {
        let chrome = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton"].enumerated().map { i, sub in
            FakeAXNode("AXButton", subrole: sub, frame: CGRect(x: CGFloat(i) * 20, y: 5, width: 14, height: 14))
        }
        let r = build(FakeTree.window(chrome + [FakeAXNode("AXGroup", frame: CGRect(x: 0, y: 30, width: 900, height: 700))]))
        XCTAssertTrue(r.snapshot.windowUnreadable)
        XCTAssertTrue(r.snapshot.elements.isEmpty)
        XCTAssertTrue(UISnapshotText.serialize(r.snapshot).contains("window content unreadable"))
    }

    func testSheetInsideWindowIsRead() {
        let sheet = FakeAXNode("AXSheet", frame: CGRect(x: 100, y: 100, width: 300, height: 200),
                               [FakeTree.button("Save", x: 300, y: 250)])
        let r = build(FakeTree.window([FakeTree.button("Toolbar", y: 10), sheet]))
        XCTAssertEqual(r.snapshot.elements.map(\.label), ["Toolbar", "Save"])
    }

    func testWebAreaFlagIsRecorded() {
        let web = FakeAXNode("AXWebArea", frame: CGRect(x: 0, y: 50, width: 900, height: 700),
                             [FakeAXNode("AXTextField", title: "Search", frame: CGRect(x: 10, y: 60, width: 200, height: 20))])
        let r = build(FakeTree.window([FakeTree.button("Back", y: 10), web]))
        XCTAssertEqual(r.records.map(\.inWebArea), [false, true])
    }

    // MARK: - 菜单

    func testMenuFlatteningSkipsAppleServicesSeparatorsAndKeepsDisabled() {
        let bar = FakeTree.menuBar([
            ("Fake", [
                FakeTree.menuItem("About Fake"),
                FakeTree.menuItem("Services", submenu: [FakeTree.menuItem("Make Sticky")]),
                FakeAXNode("AXMenuItem", frame: nil),   // 分隔线
                FakeTree.menuItem("Quit Fake"),
            ]),
            ("File", [
                FakeTree.menuItem("New Window"),
                FakeTree.menuItem("Export as PDF…", enabled: false),
                FakeTree.menuItem("Open Recent", submenu: [
                    FakeTree.menuItem("a.txt"),
                    FakeTree.menuItem("More", submenu: [
                        FakeTree.menuItem("Deep", submenu: [FakeTree.menuItem("TooDeep")]),
                    ]),
                ]),
            ]),
        ])
        let r = build(FakeTree.window([FakeTree.button("x")]), menuBar: bar)
        XCTAssertEqual(r.snapshot.menuItems, [
            MenuItemInfo(path: ["Fake", "About Fake"], enabled: true),
            MenuItemInfo(path: ["Fake", "Quit Fake"], enabled: true),
            MenuItemInfo(path: ["File", "New Window"], enabled: true),
            MenuItemInfo(path: ["File", "Export as PDF…"], enabled: false),
            MenuItemInfo(path: ["File", "Open Recent", "a.txt"], enabled: true),
        ])
        XCTAssertFalse(r.snapshot.menuItems.contains { $0.path.first == "Apple" })
    }

    func testLocalizedServicesMenuIsSkipped() {
        let bar = FakeTree.menuBar([("App", [
            FakeTree.menuItem("\u{670D}\u{52A1}", submenu: [FakeTree.menuItem("X")]),
            FakeTree.menuItem("Hide"),
        ])])
        let r = build(nil, menuBar: bar)
        XCTAssertEqual(r.snapshot.menuItems.map(\.path), [["App", "Hide"]])
    }

    func testMenuCapsAreApplied() {
        var budget = UISnapshotBudget()
        budget.maxItemsPerMenu = 5
        budget.maxMenuItems = 7
        let bar = FakeTree.menuBar([
            ("History", (0..<30).map { FakeTree.menuItem("Page \($0)") }),
            ("Window", (0..<30).map { FakeTree.menuItem("Win \($0)") }),
        ])
        let r = build(nil, menuBar: bar, budget: budget)
        XCTAssertEqual(r.snapshot.menuItems.count, 7)
        XCTAssertEqual(r.snapshot.menuItems.filter { $0.path[0] == "History" }.count, 5)
        XCTAssertTrue(r.stats.menuTruncated)
    }

    func testDisabledMenuItemsDoNotUseTheCaps() {
        var budget = UISnapshotBudget()
        budget.maxItemsPerMenu = 2
        let bar = FakeTree.menuBar([("Edit", [
            FakeTree.menuItem("Undo", enabled: false), FakeTree.menuItem("Redo", enabled: false),
            FakeTree.menuItem("Copy"), FakeTree.menuItem("Paste"), FakeTree.menuItem("Delete"),
        ])])
        let r = build(nil, menuBar: bar, budget: budget)
        XCTAssertEqual(r.snapshot.menuItems.map(\.path.last!), ["Undo", "Redo", "Copy", "Paste"])
    }

    func testMenuCharacterCap() {
        var budget = UISnapshotBudget()
        budget.maxMenuChars = 60   // "menu: File > Item N" 约 20 字一行
        let bar = FakeTree.menuBar([("File", (0..<10).map { FakeTree.menuItem("Item \($0)") })])
        let r = build(nil, menuBar: bar, budget: budget)
        XCTAssertEqual(r.snapshot.menuItems.count, 3)
        XCTAssertTrue(r.stats.menuTruncated)
    }

    // MARK: - 序列化

    func testSerializerFormat() {
        let snap = UISnapshot(
            bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Down \"loads\"",
            elements: [
                UIElementInfo(ref: "e1", role: "AXButton", label: "Back", value: nil, isSecure: false),
                UIElementInfo(ref: "e2", role: "AXSearchField", label: "Search", value: "abc", isSecure: false),
                UIElementInfo(ref: "e3", role: "AXCheckBox", label: "Wrap", value: "on", isSecure: false),
                UIElementInfo(ref: "e4", role: "AXButton", label: "", value: nil, isSecure: false),
                UIElementInfo(ref: "e5", role: "AXSecureTextField", label: "Password", value: "leak", isSecure: true),
            ],
            menuItems: [MenuItemInfo(path: ["File", "New Window"], enabled: true),
                        MenuItemInfo(path: ["File", "Export as PDF…"], enabled: false)],
            windowUnreadable: false)
        XCTAssertEqual(UISnapshotText.serialize(snap), """
        app: Finder | window: "Down \\"loads\\""
        e1 button "Back"
        e2 search "Search" = "abc"
        e3 checkbox "Wrap" = on
        e4 button
        e5 secure "Password"
        menu: File > New Window
        """, "灰掉的菜单项不写给模型")
    }

    /// 系统设置（SwiftUI）里标签页 = AXCheckBox/AXSegment、开关 = AXCheckBox/AXSwitch：
    /// 要分成 tab / switch，并带 on/off，模型才知道「切标签页」和「拨开关」不是一回事
    func testSystemSettingsSegmentsAndSwitchesAreTabsAndSwitches() {
        let tab = FakeAXNode("AXCheckBox", subrole: "AXSegment", frame: CGRect(x: 100, y: 60, width: 90, height: 22))
        tab.attrs.description = "Scroll & Zoom"
        tab.attrs.value = NSNumber(value: 0)
        let toggle = FakeAXNode("AXCheckBox", subrole: "AXSwitch", frame: CGRect(x: 500, y: 120, width: 30, height: 18))
        toggle.attrs.description = "Natural scrolling"
        toggle.attrs.value = NSNumber(value: 1)
        let plain = FakeAXNode("AXCheckBox", title: "Wrap", frame: CGRect(x: 100, y: 200, width: 60, height: 18))
        plain.attrs.value = NSNumber(value: 0)
        let tabs = FakeAXNode("AXTabGroup", frame: CGRect(x: 90, y: 55, width: 400, height: 30), [tab])
        let snap = build(FakeTree.window([tabs, toggle, plain])).snapshot
        XCTAssertEqual(snap.elements.map(\.role), ["AXTab", "AXSwitch", "AXCheckBox"])
        XCTAssertEqual(snap.elements.map(\.value), ["off", "on", "off"])
        let text = UISnapshotText.serialize(snap)
        XCTAssertTrue(text.contains("tab \"Scroll & Zoom\" = off"), text)
        XCTAssertTrue(text.contains("switch \"Natural scrolling\" = on"), text)
        XCTAssertTrue(text.contains("checkbox \"Wrap\" = off"), text)
        let plan = PlanSnapshotText.serialize(snap)
        XCTAssertTrue(plan.contains("tab \"Scroll & Zoom\" = \"off\""), plan)
        XCTAssertTrue(plan.contains("switch \"Natural scrolling\" = \"on\""), plan)
    }

    /// 系统设置左栏：每项 = 一个只有角色描述「outline row」的行 + 行里带名字的按钮。行不收，按钮照收
    func testRowsNamedOnlyByTheirRoleDescriptionAreSkipped() {
        func item(_ name: String, y: CGFloat) -> FakeAXNode {
            let row = FakeAXNode("AXRow", subrole: "AXOutlineRow", frame: CGRect(x: 0, y: y, width: 200, height: 28), [
                FakeAXNode("AXCell", frame: CGRect(x: 0, y: y, width: 200, height: 28), [
                    FakeAXNode("AXButton", title: name, frame: CGRect(x: 10, y: y, width: 180, height: 24))])])
            row.attrs.roleDescription = "outline row"
            return row
        }
        let outline = FakeAXNode("AXOutline", frame: CGRect(x: 0, y: 100, width: 200, height: 400),
                                 [item("Wi-Fi", y: 110), item("Bluetooth", y: 140)])
        let snap = build(FakeTree.window([outline])).snapshot
        XCTAssertEqual(snap.elements.map(\.role), ["AXButton", "AXButton"])
        XCTAssertEqual(snap.elements.map(\.label), ["Wi-Fi", "Bluetooth"])
    }

    func testSearchSubroleNormalizesRole() {
        let f = FakeAXNode("AXTextField", title: "Find", subrole: "AXSearchField")
        let r = build(FakeTree.window([f]))
        XCTAssertEqual(r.snapshot.elements.first?.role, "AXSearchField")
    }
}
