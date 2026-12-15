import XCTest
@testable import MicType

/// 执行器：ref 跨快照失效、过期判定、press 的动作选择与兜底、setValue 的拒绝与回落、
/// 菜单路径匹配、快捷键。全部对着假树和假环境跑——不按任何真按钮、不发任何真按键。
final class UIActionExecutorTests: XCTestCase {

    private var env: FakeActionEnv!
    private var exec: UIActionExecutor!

    override func setUp() {
        super.setUp()
        env = FakeActionEnv()
        exec = UIActionExecutor(environment: env)
    }

    private func run(_ action: DesktopAction, _ session: UIAccessSession) -> UIActionResult {
        var out: UIActionResult?
        exec.perform(action, in: session) { out = $0 }
        return out!
    }

    private func isStale(_ r: UIActionResult) -> Bool {
        r.outcome == .failed(UIAccessCopy.screenChanged) && r.path == .none
    }

    // MARK: - ref 与过期

    func testRefsFromAnOlderSnapshotAreInvalid() {
        let reader = UISnapshotReader()
        let ok = FakeTree.button("OK", y: 10)
        let app = FakeAXApp(window: FakeTree.window([ok]))
        let first = FakeTree.session(app, reader: reader)
        let second = FakeTree.session(app, reader: reader)
        XCTAssertFalse(first.isValid)
        XCTAssertTrue(second.isValid)
        XCTAssertTrue(isStale(run(.press(ref: "e1"), first)))
        XCTAssertTrue(ok.performed.isEmpty)
        XCTAssertEqual(run(.press(ref: "e1"), second).path, .axAction)
        XCTAssertEqual(ok.performed, ["AXPress"])
    }

    func testStaleWhenLabelChanges() {
        let b = FakeTree.button("Export", y: 10)
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([b])))
        b.attrs.title = "Delete"
        let r = run(.press(ref: "e1"), s)
        XCTAssertTrue(isStale(r))
        XCTAssertTrue(b.performed.isEmpty)
        XCTAssertEqual(exec.verify(ref: "e1", in: s).failureReason, .labelChanged)
    }

    func testStaleWhenRoleChanges() {
        let b = FakeTree.button("Export", y: 10)
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([b])))
        b.attrs.role = "AXLink"
        XCTAssertEqual(exec.verify(ref: "e1", in: s).failureReason, .roleChanged)
    }

    func testStaleWhenElementDisappears() {
        let b = FakeTree.button("Export", y: 10)
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([b])))
        b.alive = false
        XCTAssertEqual(exec.verify(ref: "e1", in: s).failureReason, .elementGone)
        XCTAssertTrue(isStale(run(.press(ref: "e1"), s)))
    }

    func testStaleWhenFrontmostAppChanges() {
        let b = FakeTree.button("Export", y: 10)
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([b])))
        env.frontmost = 999
        XCTAssertEqual(exec.verify(ref: "e1", in: s).failureReason, .appChanged)
        XCTAssertTrue(isStale(run(.press(ref: "e1"), s)))
        XCTAssertTrue(isStale(run(.menu(path: ["File", "New"]), s)))
        XCTAssertTrue(isStale(run(.shortcut(keys: "cmd+w"), s)))
        XCTAssertTrue(env.shortcuts.isEmpty, "App 换了就不发按键")
        XCTAssertTrue(b.performed.isEmpty)
    }

    func testUnknownRefIsStale() {
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([FakeTree.button("A")])))
        XCTAssertEqual(exec.verify(ref: "e9", in: s).failureReason, .unknownRef)
    }

    func testUnlabeledElementThatMovedFarIsStale() {
        let b = FakeTree.button(nil, x: 10, y: 10)
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([b, FakeTree.button("Other", y: 50)])))
        b.attrs.position = CGPoint(x: 400, y: 10)
        XCTAssertEqual(exec.verify(ref: "e1", in: s).failureReason, .moved)
        b.attrs.position = CGPoint(x: 15, y: 12)
        XCTAssertNil(exec.verify(ref: "e1", in: s).failureReason)
    }

    func testRowLabelFromNestedCellSurvivesVerification() {
        let text = FakeAXNode("AXStaticText", frame: CGRect(x: 0, y: 100, width: 50, height: 20))
        text.attrs.value = "Report.pdf"
        let row = FakeAXNode("AXRow", frame: CGRect(x: 0, y: 100, width: 300, height: 20),
                             [FakeAXNode("AXCell", frame: CGRect(x: 0, y: 100, width: 300, height: 20), [text])])
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([row])))
        XCTAssertEqual(s.snapshot.elements.first?.label, "Report.pdf")
        XCTAssertNil(exec.verify(ref: "e1", in: s).failureReason)
        text.attrs.value = "Other.pdf"
        XCTAssertEqual(exec.verify(ref: "e1", in: s).failureReason, .labelChanged)
    }

    // MARK: - press

    func testPressPrefersAXPress() {
        let b = FakeTree.button("OK", y: 10)
        b.actions = ["AXShowMenu", "AXPress"]
        let r = run(.press(ref: "e1"), FakeTree.session(FakeAXApp(window: FakeTree.window([b]))))
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.pressed), path: .axAction))
        XCTAssertEqual(b.performed, ["AXPress"])
    }

    func testPrimaryActionSelection() {
        XCTAssertEqual(UIElementRules.primaryAction(role: "AXButton", actions: ["AXConfirm", "AXShowMenu"]), "AXConfirm")
        XCTAssertEqual(UIElementRules.primaryAction(role: "AXRow", actions: ["AXPick"]), "AXPick")
        XCTAssertEqual(UIElementRules.primaryAction(role: "AXPopUpButton", actions: ["AXShowMenu"]), "AXShowMenu")
        XCTAssertNil(UIElementRules.primaryAction(role: "AXButton", actions: ["AXShowMenu"]),
                     "普通按钮上的 AXShowMenu 是右键菜单，不能当点击")
        XCTAssertNil(UIElementRules.primaryAction(role: "AXButton", actions: []))
    }

    func testCannotCompleteCountsAsDone() {
        let b = FakeTree.button("Export…", y: 10)
        b.actionResult = .cannotComplete
        let r = run(.press(ref: "e1"), FakeTree.session(FakeAXApp(window: FakeTree.window([b]))))
        XCTAssertEqual(r.path, .axAction)
        XCTAssertEqual(r.outcome, .done(UIAccessCopy.pressed))
    }

    func testNoActionFallsBackToSimulatedClickAtCenter() {
        let row = FakeAXNode("AXRow", title: "Item", frame: CGRect(x: 100, y: 200, width: 200, height: 20))
        let inner = FakeAXNode("AXCell", frame: CGRect(x: 100, y: 200, width: 200, height: 20))
        row.kids = [inner]
        let app = FakeAXApp(window: FakeTree.window([row]))
        app.hit = inner   // 命中的是行里面的东西：算命中目标
        let r = run(.press(ref: "e1"), FakeTree.session(app))
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.pressedBySimulatedClick), path: .simulatedClick))
        XCTAssertEqual(env.clicks, [CGPoint(x: 200, y: 210)])
    }

    func testFailedActionAlsoFallsBackToClick() {
        let b = FakeTree.button("OK", y: 10)
        b.actionResult = .failed
        let app = FakeAXApp(window: FakeTree.window([b]))
        app.hit = b
        XCTAssertEqual(run(.press(ref: "e1"), FakeTree.session(app)).path, .simulatedClick)
    }

    func testClickRefusedWhenSomethingElseIsOnTop() {
        let row = FakeAXNode("AXRow", title: "Item", frame: CGRect(x: 100, y: 200, width: 200, height: 20))
        let app = FakeAXApp(window: FakeTree.window([row]))
        app.hit = FakeTree.button("Overlay")   // 别的东西挡在上面
        let r = run(.press(ref: "e1"), FakeTree.session(app))
        XCTAssertEqual(r.outcome, .failed(UIAccessCopy.targetCovered))
        XCTAssertTrue(env.clicks.isEmpty)
        app.hit = nil
        XCTAssertEqual(run(.press(ref: "e1"), FakeTree.session(app)).outcome, .failed(UIAccessCopy.targetCovered))
        XCTAssertTrue(env.clicks.isEmpty)
    }

    func testPressOnTextFieldFocusesIt() {
        let f = FakeAXNode("AXTextField", title: "Search", frame: CGRect(x: 0, y: 10, width: 200, height: 20))
        let r = run(.press(ref: "e1"), FakeTree.session(FakeAXApp(window: FakeTree.window([f]))))
        XCTAssertEqual(r.path, .focus)
        XCTAssertEqual(f.attrs.focused, true)
    }

    // MARK: - 网页里的 press：要看到效果

    /// 窗口 > AXWebArea > 一个结果链接（像 Google 结果页）
    private func webPage() -> (FakeAXApp, FakeAXNode, FakeAXNode) {
        let link = FakeAXNode("AXLink", title: "Riyadh weather", frame: CGRect(x: 100, y: 300, width: 300, height: 40))
        link.actions = ["AXPress", "AXShowMenu", "AXScrollToVisible"]
        let web = FakeAXNode("AXWebArea", frame: CGRect(x: 0, y: 80, width: 1000, height: 720), [link])
        let window = FakeTree.window([web], title: "Search - Google Chrome")
        let app = FakeAXApp(window: window)
        app.hit = link
        return (app, window, link)
    }

    func testWebPressThatOpensAPageIsDone() {
        let (app, window, link) = webPage()
        link.onPerform = { _ in window.attrs.title = "Riyadh Weather - Google Chrome" }
        let r = run(.press(ref: "e1"), FakeTree.session(app))
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.pressed), path: .axAction))
        XCTAssertTrue(env.clicks.isEmpty)
    }

    func testWebPressWithoutEffectFallsBackToARealClickAtTheCurrentFrame() {
        let (app, window, link) = webPage()
        let s = FakeTree.session(app)
        link.attrs.position = CGPoint(x: 100, y: 500)          // 快照之后页面重排，链接挪了位置（名字没变）
        env.onClick = { _ in window.attrs.title = "Riyadh Weather - Google Chrome" }
        let r = run(.press(ref: "e1"), s)
        XCTAssertEqual(link.performed, ["AXPress"])
        XCTAssertEqual(env.clicks, [CGPoint(x: 250, y: 520)], "点在此刻的位置，不是快照时的")
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.pressedBySimulatedClick), path: .simulatedClick))
    }

    func testWebPressThatChangesNothingFailsHonestly() {
        let (app, _, link) = webPage()
        let r = run(.press(ref: "e1"), FakeTree.session(app))
        XCTAssertEqual(link.performed, ["AXPress"])
        XCTAssertEqual(env.clicks.count, 1)
        XCTAssertEqual(r.outcome, .failed(UIAccessCopy.pressNoEffect), "AX 说成功、真点也没反应：绝不报已点击")
    }

    func testWebLinkOutsideTheWindowIsScrolledIntoViewBeforeClicking() {
        let (app, window, link) = webPage()
        let s = FakeTree.session(app)
        link.attrs.position = CGPoint(x: 100, y: 1500)
        link.onPerform = { action in
            if action == "AXScrollToVisible" { link.attrs.position = CGPoint(x: 100, y: 400) }
        }
        env.onClick = { _ in window.attrs.title = "Riyadh Weather - Google Chrome" }
        let r = run(.press(ref: "e1"), s)
        XCTAssertEqual(link.performed, ["AXPress", "AXScrollToVisible"])
        XCTAssertEqual(env.clicks, [CGPoint(x: 250, y: 420)])
        XCTAssertEqual(r.path, .simulatedClick)
    }

    func testWebClickFallbackRefusesWhenSomethingElseIsOnTop() {
        let (app, _, _) = webPage()
        app.hit = FakeTree.button("Cookie banner")
        let r = run(.press(ref: "e1"), FakeTree.session(app))
        XCTAssertEqual(r.outcome, .failed(UIAccessCopy.targetCovered))
        XCTAssertTrue(env.clicks.isEmpty)
    }

    func testWebPressThatChangesTheElementsCountsAsAnEffect() {
        let (app, _, link) = webPage()
        // 展开 / 切换这类按钮：标题不变，元素变了，也算有反应——不再补点（补点会把它又切回去）
        link.onPerform = { _ in link.attrs.title = "Riyadh weather (expanded)" }
        let r = run(.press(ref: "e1"), FakeTree.session(app))
        XCTAssertTrue(env.clicks.isEmpty)
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.pressed), path: .axAction))
    }

    func testAReRenderedWebLinkIsFoundAgainByRoleAndName() {
        let (app, window, link) = webPage()
        let s = FakeTree.session(app)
        // 页面重画：旧链接没了，名字一样的新链接顶上来
        link.alive = false
        let fresh = FakeAXNode("AXLink", title: "Riyadh weather", frame: CGRect(x: 100, y: 320, width: 300, height: 40))
        fresh.actions = ["AXPress"]
        fresh.onPerform = { _ in window.attrs.title = "Riyadh Weather - Google Chrome" }
        window.kids[0].kids = [fresh]
        let r = run(.press(ref: "e1"), s)
        XCTAssertEqual(fresh.performed, ["AXPress"])
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.pressed), path: .axAction))
    }

    func testAReRenderedLinkWithTwoNamesakesStaysStale() {
        let (app, window, link) = webPage()
        let s = FakeTree.session(app)
        link.alive = false
        let a = FakeAXNode("AXLink", title: "Riyadh weather", frame: CGRect(x: 100, y: 320, width: 300, height: 40))
        let b = FakeAXNode("AXLink", title: "Riyadh weather", frame: CGRect(x: 100, y: 400, width: 300, height: 40))
        a.actions = ["AXPress"]; b.actions = ["AXPress"]
        window.kids[0].kids = [a, b]
        XCTAssertTrue(isStale(run(.press(ref: "e1"), s)), "拿不准是哪一个：不按")
        XCTAssertTrue(a.performed.isEmpty && b.performed.isEmpty)
    }

    func testWebClickFallbackNeedsTheAppStillInFront() {
        let (app, _, link) = webPage()
        link.onPerform = { [env] _ in env?.frontmost = 999 }
        let r = run(.press(ref: "e1"), FakeTree.session(app))
        XCTAssertTrue(isStale(r))
        XCTAssertTrue(env.clicks.isEmpty)
    }

    // MARK: - setValue

    private func field(_ title: String = "Name", secure: Bool = false) -> FakeAXNode {
        let f = FakeAXNode("AXTextField", title: title, subrole: secure ? "AXSecureTextField" : nil,
                           frame: CGRect(x: 0, y: 10, width: 200, height: 20))
        f.attrs.value = "old"
        return f
    }

    func testSetValueRefusesSecureFields() {
        let pw = field("Password", secure: true)
        let r = run(.setValue(ref: "e1", text: "x"), FakeTree.session(FakeAXApp(window: FakeTree.window([pw]))))
        XCTAssertEqual(r, UIActionResult(outcome: .refused(UIAccessCopy.secureField), path: .none))
        XCTAssertTrue(pw.setValueCalls.isEmpty)
        XCTAssertTrue(env.pastes.isEmpty)
    }

    func testSetValueRefusesFieldThatBecameSecure() {
        let f = field()
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([f])))
        f.attrs.subrole = "AXSecureTextField"
        // 角色变了：先被过期核对拦下，绝不写入
        let r = run(.setValue(ref: "e1", text: "x"), s)
        XCTAssertNotEqual(r.path, .axValue)
        XCTAssertTrue(f.setValueCalls.isEmpty)
        XCTAssertTrue(env.pastes.isEmpty)
    }

    func testSetValueOnNonTextElementFails() {
        let r = run(.setValue(ref: "e1", text: "x"),
                    FakeTree.session(FakeAXApp(window: FakeTree.window([FakeTree.button("OK")]))))
        XCTAssertEqual(r.outcome, .failed(UIAccessCopy.notTextField))
    }

    func testSetValueViaAXWithReadBack() {
        let f = field()
        let r = run(.setValue(ref: "e1", text: "MicType"), FakeTree.session(FakeAXApp(window: FakeTree.window([f]))))
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.filled), path: .axValue))
        XCTAssertEqual(f.attrs.value as? String, "MicType")
        XCTAssertTrue(env.pastes.isEmpty)
        XCTAssertFalse(env.shortcuts.contains("return"), "绝不按回车")
    }

    func testReadBackMismatchFallsBackToPaste() {
        let f = field()
        f.valueSticks = false
        env.onPaste = { f.attrs.value = $0 }
        let r = run(.setValue(ref: "e1", text: "MicType"), FakeTree.session(FakeAXApp(window: FakeTree.window([f]))))
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.filledByPaste), path: .paste))
        XCTAssertEqual(env.pastes, ["MicType"])
        XCTAssertEqual(f.setValueCalls, ["MicType"])
        XCTAssertTrue(env.shortcuts.allSatisfy { !$0.hasSuffix("return") })
    }

    func testWebFieldGoesStraightToPasteAndSelectAllFallsBackToCmdA() {
        let f = field("Search")
        f.selectAllAccepted = false
        let web = FakeAXNode("AXWebArea", frame: CGRect(x: 0, y: 0, width: 900, height: 700), [f])
        env.onPaste = { f.attrs.value = $0 }
        let r = run(.setValue(ref: "e1", text: "MicType"), FakeTree.session(FakeAXApp(window: FakeTree.window([web]))))
        XCTAssertEqual(r.path, .paste)
        XCTAssertTrue(f.setValueCalls.isEmpty, "网页框不走写值")
        XCTAssertEqual(env.shortcuts, ["cmd+a"])
    }

    /// 2026-12-15 Chrome 实测：设焦点后立刻读是 false，约 50 ms 后才是 true——原先当场判「光标放不进去」
    func testWebFieldFocusThatLandsLateStillPastes() {
        let f = field("Email")
        f.focusLagReads = 3
        let web = FakeAXNode("AXWebArea", frame: CGRect(x: 0, y: 0, width: 900, height: 700), [f])
        env.onPaste = { f.attrs.value = $0 }
        let r = run(.setValue(ref: "e1", text: "a@b.c"), FakeTree.session(FakeAXApp(window: FakeTree.window([web]))))
        XCTAssertEqual(r.path, .paste)
        XCTAssertEqual(env.pastes.count, 1)
    }

    func testPasteNotAttemptedWhenFocusFails() {
        let f = field()
        f.valueSettable = false
        f.focusAccepted = false
        let r = run(.setValue(ref: "e1", text: "x"), FakeTree.session(FakeAXApp(window: FakeTree.window([f]))))
        XCTAssertEqual(r.outcome, .failed(UIAccessCopy.focusFailed))
        XCTAssertTrue(env.pastes.isEmpty)
    }

    func testPasteThatDidNotLandIsReported() {
        let f = field()
        f.valueSettable = false
        // 粘贴后值没变
        let r = run(.setValue(ref: "e1", text: "MicType"), FakeTree.session(FakeAXApp(window: FakeTree.window([f]))))
        XCTAssertEqual(r, UIActionResult(outcome: .failed(UIAccessCopy.fillFailed), path: .paste))
    }

    func testPasteIntoFieldWithoutValueIsUnconfirmed() {
        let f = field()
        f.valueSettable = false
        f.attrs.value = nil
        let r = run(.setValue(ref: "e1", text: "MicType"), FakeTree.session(FakeAXApp(window: FakeTree.window([f]))))
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.filledUnconfirmed), path: .paste))
    }

    // MARK: - 菜单

    private func menuSession() -> (UIAccessSession, [String: FakeAXNode]) {
        let export = FakeTree.menuItem("Export as PDF…")
        let disabled = FakeTree.menuItem("Print...", enabled: false)
        let sticky = FakeTree.menuItem("Make Sticky")
        let about = FakeTree.menuItem("About This Mac")
        let bar = FakeTree.menuBar([
            ("App", [FakeTree.menuItem("Services", submenu: [sticky])]),
            ("File", [export, disabled, FakeTree.menuItem("Open Recent", submenu: [FakeTree.menuItem("a.txt")])]),
        ])
        // 苹果菜单里换成可追踪的那一项
        bar.kids[0].kids[0].kids = [about]
        let app = FakeAXApp(window: FakeTree.window([FakeTree.button("x")]), menuBar: bar)
        return (FakeTree.session(app), ["export": export, "disabled": disabled, "sticky": sticky, "about": about])
    }

    func testMenuPathMatchingIsTolerant() {
        XCTAssertTrue(UIMenuResolver.matches("Export as PDF…", "export as pdf..."))
        XCTAssertTrue(UIMenuResolver.matches("Export as PDF...", "Export as PDF"))
        XCTAssertTrue(UIMenuResolver.matches("  New   Window ", "new window"))
        XCTAssertFalse(UIMenuResolver.matches("Export", "Export as PDF"))
        XCTAssertFalse(UIMenuResolver.matches("…", ""))

        let (s, items) = menuSession()
        let r = run(.menu(path: ["file", "Export as PDF..."]), s)
        XCTAssertEqual(r, UIActionResult(outcome: .done(UIAccessCopy.menuDone), path: .menu))
        XCTAssertEqual(items["export"]!.performed, ["AXPress"])
    }

    func testMenuFailures() {
        let (s, items) = menuSession()
        XCTAssertEqual(run(.menu(path: ["File", "Print"]), s).outcome, .failed(UIAccessCopy.menuDisabled))
        XCTAssertTrue(items["disabled"]!.performed.isEmpty)
        XCTAssertEqual(run(.menu(path: ["File", "Open Recent"]), s).outcome, .failed(UIAccessCopy.menuIsSubmenu))
        XCTAssertEqual(run(.menu(path: ["File", "Nope"]), s).outcome, .failed(UIAccessCopy.menuNotFound))
        XCTAssertEqual(run(.menu(path: ["File"]), s).outcome, .failed(UIAccessCopy.menuNotFound))
        XCTAssertEqual(run(.menu(path: ["Apple", "About This Mac"]), s).outcome, .failed(UIAccessCopy.menuNotFound))
        XCTAssertEqual(run(.menu(path: ["App", "Services", "Make Sticky"]), s).outcome, .failed(UIAccessCopy.menuNotFound))
        XCTAssertTrue(items["about"]!.performed.isEmpty)
        XCTAssertTrue(items["sticky"]!.performed.isEmpty)
    }

    func testNestedMenuPathResolves() {
        let (s, _) = menuSession()
        XCTAssertEqual(run(.menu(path: ["File", "Open Recent", "a.txt"]), s).path, .menu)
    }

    // MARK: - 快捷键

    func testShortcutParsingTable() {
        let accept: [(String, String)] = [
            ("cmd+t", "cmd+t"),
            ("Cmd+Shift+N", "shift+cmd+n"),
            ("ctrl+tab", "ctrl+tab"),
            ("cmd+left", "cmd+left"),
            ("command + option + i", "opt+cmd+i"),
            ("⌘+w", "cmd+w"),
            ("ctrl+shift+tab", "ctrl+shift+tab"),
            ("esc", "escape"),
            ("f5", "f5"),
            ("cmd+,", "cmd+,"),
            ("alt+cmd+esc", "opt+cmd+escape"),
            ("cmd+enter", "cmd+return"),
            ("pagedown", "pagedown"),
        ]
        for (raw, canonical) in accept {
            XCTAssertEqual(UIShortcut.parse(raw)?.canonical, canonical, raw)
        }
        let reject = ["", "cmd", "cmd+shift", "t", "shift+a", "cmd+t+w", "cmd+cmd+t", "cmd+foo",
                      "cmd++", "hello world", "cmd+", "+t", "cmd+tt"]
        for raw in reject {
            XCTAssertNil(UIShortcut.parse(raw), raw)
        }
    }

    func testShortcutExposesModifiersAndKey() {
        let s = UIShortcut.parse("cmd+shift+n")!
        XCTAssertEqual(s.modifiers, [.command, .shift])
        XCTAssertEqual(s.key, "n")
        XCTAssertTrue(s.cgFlags.contains(.maskCommand))
        XCTAssertTrue(s.cgFlags.contains(.maskShift))
        XCTAssertFalse(s.cgFlags.contains(.maskControl))
    }

    func testShortcutExecution() {
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([FakeTree.button("x")])))
        XCTAssertEqual(run(.shortcut(keys: "ctrl+tab"), s),
                       UIActionResult(outcome: .done(UIAccessCopy.shortcutDone), path: .shortcut))
        XCTAssertEqual(env.shortcuts, ["ctrl+tab"])
        XCTAssertEqual(run(.shortcut(keys: "cmd+banana"), s).outcome, .failed(UIAccessCopy.badShortcut))
        XCTAssertEqual(env.shortcuts, ["ctrl+tab"])
    }

    // MARK: - 不归这里

    func testNonUIActionsAreNotMine() {
        XCTAssertFalse(UIActionExecutor.handles(.openApp(name: "Safari")))
        XCTAssertFalse(UIActionExecutor.handles(.say("hi")))
        XCTAssertTrue(UIActionExecutor.handles(.press(ref: "e1")))
        let s = FakeTree.session(FakeAXApp(window: FakeTree.window([FakeTree.button("x")])))
        XCTAssertEqual(run(.openURL("https://example.com"), s),
                       UIActionResult(outcome: .failed(UIAccessCopy.notUIAction), path: .none))
    }
}

private extension Result where Success == UIActionExecutor.Verified, Failure == UIStaleError {
    var failureReason: UIStaleReason? {
        if case .failure(let e) = self { return e.reason }
        return nil
    }
}
