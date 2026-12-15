import AppKit

// 执行四种界面动作：.menu / .shortcut / .press / .setValue。
// 安全策略不在这里（另一块在调用前做完）；这里只保证「动手的对象就是快照里那个」：
// 动手前重读角色和名字、确认 App 还在前台，对不上就报「界面变了」，绝不去点别的东西。

/// 执行走的是哪条路（日志与调用方用；不含任何界面文字）
enum UIActionPath: String, Equatable {
    case axAction        // AXPress / AXConfirm / AXPick / AXShowMenu
    case focus           // 输入框：只放光标
    case simulatedClick  // 没有可用的 AX 动作，退到在元素中心模拟鼠标点击
    case axValue         // 直接写 AXValue 并回读确认
    case paste           // 写值不被 App 接受，退到现有的剪贴板 + ⌘V 插入
    case menu
    case shortcut
    case none            // 没动手（拒绝 / 失败 / 过期 / 不归这里）
}

struct UIActionResult: Equatable {
    let outcome: ActionOutcome
    let path: UIActionPath
}

/// 过期原因（只进日志）
enum UIStaleReason: String, Equatable {
    case sessionExpired   // 之后又读过一次界面，这份 ref 作废
    case appChanged       // 前台换了 App
    case unknownRef       // 快照里没有这个 ref
    case elementGone      // 元素已经不在了
    case roleChanged
    case labelChanged
    case moved            // 无名元素位置大变：拿不准还是不是它
}

/// 执行器用到的系统能力。真实现发 CGEvent / 走 TextInserter；单测用假的记账
protocol UIActionEnvironment: AnyObject {
    func frontmostPID() -> pid_t?
    func click(at point: CGPoint)
    /// 只把鼠标移过去（不按）：让悬停才出现的按钮先出来
    func hover(at point: CGPoint)
    func post(_ shortcut: UIShortcut) -> Bool
    /// 用 App 现有的粘贴式插入（TextInserter：存剪贴板 → ⌘V → 还原）把文字送进当前焦点
    func paste(_ text: String, bundleID: String, completion: @escaping () -> Void)
    func after(_ seconds: Double, _ block: @escaping () -> Void)
}

final class UIActionExecutor {
    static let shared = UIActionExecutor(environment: LiveUIActionEnvironment())

    let env: UIActionEnvironment
    /// 无名元素允许的位移（pt）：超过就当「可能换了个东西」
    static let unlabeledMoveTolerance: CGFloat = 24
    /// 粘贴后等多久回读确认
    static let pasteReadBackDelay: Double = 0.35

    init(environment: UIActionEnvironment) {
        self.env = environment
    }

    /// 这一步归不归界面操作管
    static func handles(_ action: DesktopAction) -> Bool {
        switch action {
        case .menu, .shortcut, .press, .setValue: return true
        default: return false
        }
    }

    /// 入口：在 UIAccess 串行队列上执行，completion 在主线程回调
    func execute(_ action: DesktopAction, in session: UIAccessSession,
                 completion: @escaping (UIActionResult) -> Void) {
        UISnapshotReader.queue.async {
            self.perform(action, in: session) { result in
                DispatchQueue.main.async { completion(result) }
            }
        }
    }

    /// 在调用线程上执行（单测直接调）。completion 可能同步回调，也可能在 env.after 之后
    func perform(_ action: DesktopAction, in session: UIAccessSession,
                 completion: @escaping (UIActionResult) -> Void) {
        let kind = Self.kindName(action)
        let finish: (UIActionResult, String) -> Void = { result, extra in
            Log.info("UIAccess action kind=\(kind) result=\(Self.outcomeName(result.outcome))"
                     + " path=\(result.path.rawValue)" + (extra.isEmpty ? "" : " \(extra)"))
            completion(result)
        }
        switch action {
        case .press(let ref):
            press(ref: ref, session: session, finish: finish)
        case .setValue(let ref, let text):
            setValue(ref: ref, text: text, session: session, finish: finish)
        case .menu(let path):
            menu(path: path, session: session, finish: finish)
        case .shortcut(let keys):
            shortcut(keys: keys, session: session, finish: finish)
        default:
            finish(UIActionResult(outcome: .failed(UIAccessCopy.notUIAction), path: .none), "reason=not-mine")
        }
    }

    // MARK: - 过期核对

    struct Verified {
        let record: UIElementRecord
        let live: UIAXAttributes
    }

    /// 动手前的身份核对：会话没作废、App 还在前台、元素还在、角色与名字没变
    func verify(ref: String, in session: UIAccessSession) -> Result<Verified, UIStaleError> {
        guard session.isValid else { return .failure(.init(.sessionExpired)) }
        guard env.frontmostPID() == session.pid else { return .failure(.init(.appChanged)) }
        guard let record = session.record(for: ref) else { return .failure(.init(.unknownRef)) }
        guard let live = record.node.read() else { return .failure(.init(.elementGone)) }
        guard UIElementRules.normalizedRole(live) == record.info.role else { return .failure(.init(.roleChanged)) }
        var label = UIElementRules.primaryLabel(live)
        if label.isEmpty {
            // 与快照时同一套兜底（同样只看前几个孩子），否则同一个元素会被算出两个名字
            let titleAttrs = live.titleElement?.read()
            let texts = UIElementRules.textCandidates(of: live) { $0.read() }
            label = UIElementRules.resolveLabel(live, titleElement: titleAttrs, children: texts)
        }
        guard label == record.info.label else { return .failure(.init(.labelChanged)) }
        // 名字和值都空的元素，靠位置再兜一道（同一位置的同类无名按钮，大概率还是它）
        if record.info.label.isEmpty, let then = record.frame, let now = live.frame {
            let dx = abs(then.midX - now.midX), dy = abs(then.midY - now.midY)
            if dx > Self.unlabeledMoveTolerance || dy > Self.unlabeledMoveTolerance {
                return .failure(.init(.moved))
            }
        }
        return .success(Verified(record: record, live: live))
    }

    /// 网页重新渲染会把元素整个换掉（旧的 AX 对象失效，名字一样的新对象顶上来）：这时在当前页面里找
    /// **角色和名字都一样、且只有一个**的元素当成它；找不到或不止一个就仍算「界面变了」。
    /// 2026-12-15 本地复现（每 1.5 s 重画一次列表的结果页）：规划要 1–2 s，按下去时旧元素总是已经没了
    func verifyOrRelocate(ref: String, in session: UIAccessSession) -> Result<Verified, UIStaleError> {
        let first = verify(ref: ref, in: session)
        guard case .failure(let e) = first, e.reason == .elementGone,
              let record = session.record(for: ref), record.inWebArea, !record.info.label.isEmpty else { return first }
        var b = UISnapshotBudget()
        b.maxMenuNodes = 0
        var builder = UISnapshotBuilder()
        builder.budget = b
        let now = builder.build(app: session.app, bundleID: session.bundleID, appName: "")
        let same = now.records.filter {
            $0.inWebArea && $0.info.role == record.info.role && $0.info.label == record.info.label
        }
        guard same.count == 1, let live = same[0].node.read() else { return first }
        Log.info("UIAccess relocated ref=\(ref) reason=re-rendered")
        return .success(Verified(record: UIElementRecord(info: record.info, node: same[0].node, frame: same[0].frame,
                                                         inWebArea: true), live: live))
    }

    private func stale(_ e: UIStaleError, _ finish: (UIActionResult, String) -> Void) {
        finish(UIActionResult(outcome: .failed(UIAccessCopy.screenChanged), path: .none), "stale=\(e.reason.rawValue)")
    }

    // MARK: - press

    private func press(ref: String, session: UIAccessSession, finish: @escaping (UIActionResult, String) -> Void) {
        let v: Verified
        switch verifyOrRelocate(ref: ref, in: session) {
        case .failure(let e): return stale(e, finish)
        case .success(let ok): v = ok
        }
        let node = v.record.node
        let role = v.record.info.role
        guard v.live.enabled != false else {
            return finish(UIActionResult(outcome: .failed(UIAccessCopy.pressFailed), path: .none), "reason=disabled")
        }

        // 输入框的「点一下」= 把光标放进去
        if UIElementRules.textEntryRoles.contains(role) || role == "AXSecureTextField" {
            if node.setFocused() {
                return finish(UIActionResult(outcome: .done(UIAccessCopy.focused), path: .focus), "")
            }
            return clickFallback(v, session: session, finish: finish)
        }

        // 网页里的链接 / 按钮：AX 说「成功」不算数，要看到页面有变化（2026-12-15 用户真机：Google 结果链接
        // AXPress 回了成功，页面没动，报告却说「已点击」）
        let before = v.record.inWebArea ? Self.fingerprint(session.app) : nil

        if let action = UIElementRules.primaryAction(role: role, actions: node.actionNames()) {
            let result = node.perform(action)
            switch result {
            case .success, .cannotComplete:
                if let before {
                    return awaitEffect(since: before, session: session, polls: Self.effectPolls) { [self] seen in
                        if seen {
                            return finish(UIActionResult(outcome: .done(UIAccessCopy.pressed), path: .axAction),
                                          "action=\(action) effect=seen")
                        }
                        // 没反应：重新核对元素，退到在它此刻的位置真点一下，再看一次
                        webClickFallback(ref: ref, before: before, session: session, reason: "no-effect",
                                         finish: finish)
                    }
                }
                // 按钮弹出了模态框时 App 要等它关掉才回话，超时拿到 cannotComplete——动作其实已经做了
                return finish(UIActionResult(outcome: .done(UIAccessCopy.pressed), path: .axAction),
                              "action=\(action)" + (result == .cannotComplete ? " confirmed=false" : ""))
            case .failed:
                break
            }
        }
        if let before {
            return webClickFallback(ref: ref, before: before, session: session, reason: "no-action", finish: finish)
        }
        clickFallback(v, session: session, finish: finish)
    }

    // MARK: - 网页按下后的效果确认

    /// 看页面有没有变化：每 effectPollStep 秒看一次，最多 effectPolls 次（共约 1.5 s）
    static let effectPollStep: Double = 0.25
    static let effectPolls = 6
    static let fingerprintElements = 60

    /// 页面「长什么样」的指纹：焦点窗口标题 + 可操作元素（角色 + 名字）。开了新页面 / 新标签页，标题就变；
    /// 展开、切换这类按钮，元素会变。只读窗口，不读菜单，节点和时间都封顶
    struct PageFingerprint: Equatable {
        var title: String?
        var elements: [String]
    }

    static func fingerprint(_ app: UIAXApp) -> PageFingerprint {
        var b = UISnapshotBudget()
        b.maxWindowNodes = 1500
        b.windowTimeBudget = 0.3
        b.maxMenuNodes = 0
        var builder = UISnapshotBuilder()
        builder.budget = b
        let snap = builder.build(app: app, bundleID: "", appName: "").snapshot
        // 只比前 fingerprintElements 个：大页面按时间截断时，截断点前后不一，比全部会把「没变」看成「变了」
        return PageFingerprint(title: snap.windowTitle,
                               elements: snap.elements.prefix(fingerprintElements).map { $0.role + "|" + $0.label })
    }

    private func awaitEffect(since before: PageFingerprint, session: UIAccessSession, polls: Int,
                             _ done: @escaping (Bool) -> Void) {
        env.after(Self.effectPollStep) { [self] in
            if Self.fingerprint(session.app) != before { return done(true) }
            guard polls > 1 else { return done(false) }
            awaitEffect(since: before, session: session, polls: polls - 1, done)
        }
    }

    /// 网页元素的真点击：重新核对（角色 + 名字没变、App 还在前台）→ 不在窗口里就先滚进来 → 命中测试 →
    /// 点 → 再看页面有没有变化。还是没反应就如实说失败，绝不报「已点击」
    private func webClickFallback(ref: String, before: PageFingerprint, session: UIAccessSession, reason: String,
                                  finish: @escaping (UIActionResult, String) -> Void) {
        let v: Verified
        switch verifyOrRelocate(ref: ref, in: session) {
        case .failure(let e): return stale(e, finish)
        case .success(let ok): v = ok
        }
        var live = v.live
        if let frame = live.frame, let win = session.app.focusedWindow()?.read()?.frame,
           !win.contains(CGPoint(x: frame.midX, y: frame.midY)),
           v.record.node.actionNames().contains("AXScrollToVisible") {
            _ = v.record.node.perform("AXScrollToVisible")
            live = v.record.node.read() ?? live
        }
        guard let frame = live.frame, frame.width > 0, frame.height > 0 else {
            return finish(UIActionResult(outcome: .failed(UIAccessCopy.pressNoEffect), path: .none),
                          "fallback=click reason=\(reason) no-frame")
        }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let win = session.app.focusedWindow()?.read()?.frame, !win.contains(center) {
            return finish(UIActionResult(outcome: .failed(UIAccessCopy.targetCovered), path: .none),
                          "fallback=click reason=\(reason) offscreen")
        }
        guard env.frontmostPID() == session.pid else { return stale(.init(.appChanged), finish) }
        guard let hit = session.app.element(at: center), Self.isSameOrInside(hit, target: v.record.node) else {
            return finish(UIActionResult(outcome: .failed(UIAccessCopy.targetCovered), path: .none),
                          "fallback=click reason=\(reason) hit-test")
        }
        env.click(at: center)
        awaitEffect(since: before, session: session, polls: Self.effectPolls) { seen in
            if seen {
                finish(UIActionResult(outcome: .done(UIAccessCopy.pressedBySimulatedClick), path: .simulatedClick),
                       "fallback=click reason=\(reason) effect=seen")
            } else {
                finish(UIActionResult(outcome: .failed(UIAccessCopy.pressNoEffect), path: .simulatedClick),
                       "fallback=click reason=\(reason) effect=none")
            }
        }
    }

    /// 最后一招：在元素中心模拟鼠标点击。先做命中测试——那一点上最上层的必须是目标本身或它里面的东西，
    /// 否则（被别的窗口挡住、滚出了可见区）宁可不点
    private func clickFallback(_ v: Verified, session: UIAccessSession,
                               finish: @escaping (UIActionResult, String) -> Void) {
        guard let frame = v.live.frame, frame.width > 0, frame.height > 0 else {
            return finish(UIActionResult(outcome: .failed(UIAccessCopy.pressFailed), path: .none), "reason=no-frame")
        }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard let hit = session.app.element(at: center), Self.isSameOrInside(hit, target: v.record.node) else {
            return finish(UIActionResult(outcome: .failed(UIAccessCopy.targetCovered), path: .none), "reason=hit-test")
        }
        env.click(at: center)
        finish(UIActionResult(outcome: .done(UIAccessCopy.pressedBySimulatedClick), path: .simulatedClick),
               "fallback=simulated-click")
    }

    static func isSameOrInside(_ hit: UIAXNode, target: UIAXNode) -> Bool {
        var cur: UIAXNode? = hit
        var steps = 0
        while let c = cur, steps < 16 {
            if c.isSame(as: target) { return true }
            cur = c.parent()
            steps += 1
        }
        return false
    }

    // MARK: - setValue

    private func setValue(ref: String, text: String, session: UIAccessSession,
                          finish: @escaping (UIActionResult, String) -> Void) {
        // 密码框：快照里标过的直接拒，不必再碰它
        if let r = session.record(for: ref), r.info.isSecure {
            return finish(UIActionResult(outcome: .refused(UIAccessCopy.secureField), path: .none), "reason=secure")
        }
        let v: Verified
        switch verify(ref: ref, in: session) {
        case .failure(let e): return stale(e, finish)
        case .success(let ok): v = ok
        }
        // 再按现场的角色查一遍（快照之后才变成密码框的极端情况）
        guard !UIElementRules.isSecure(v.live) else {
            return finish(UIActionResult(outcome: .refused(UIAccessCopy.secureField), path: .none), "reason=secure")
        }
        guard UIElementRules.textEntryRoles.contains(v.record.info.role) else {
            return finish(UIActionResult(outcome: .failed(UIAccessCopy.notTextField), path: .none), "reason=not-text")
        }
        let node = v.record.node

        // 网页 / Electron 里的输入框：改 AXValue 能改掉 DOM 里的值，但页面自己的输入事件常常不触发
        // （React 这类受控输入框会把值又改回去，或提交时用的还是旧值）。直接走粘贴，和用户手打一样。
        if v.record.inWebArea || !node.canSetValue() {
            return pasteFallback(node: node, text: text, session: session,
                                 reason: v.record.inWebArea ? "web" : "not-settable", finish: finish)
        }
        _ = node.setFocused()
        if node.setStringValue(text), let back = node.read()?.value as? String, back == text {
            return finish(UIActionResult(outcome: .done(UIAccessCopy.filled), path: .axValue), "")
        }
        pasteFallback(node: node, text: text, session: session, reason: "read-back-mismatch", finish: finish)
    }

    /// 放光标 → 全选原有内容 → 走 TextInserter 粘贴 → 回读确认。绝不按回车
    private func pasteFallback(node: UIAXNode, text: String, session: UIAccessSession, reason: String,
                               finish: @escaping (UIActionResult, String) -> Void) {
        _ = node.setFocused()
        // 光标没进去就别粘：⌘V 会落到别的地方。网页框的 AXFocused 是异步更新的（2026-12-15 Chrome 实测：
        // 设完立刻读是 false，约 50 ms 后才是 true），所以短轮询一下再判
        waitForFocus(node, attemptsLeft: Self.focusPollAttempts) { [self] focused in
            guard focused else {
                return finish(UIActionResult(outcome: .failed(UIAccessCopy.focusFailed), path: .none),
                              "fallback=paste reason=\(reason) focus=false")
            }
            pasteFocused(node: node, text: text, session: session, reason: reason, finish: finish)
        }
    }

    /// 等焦点：最多 focusPollAttempts × focusPollStep 秒
    static let focusPollAttempts = 6
    static let focusPollStep: Double = 0.05

    private func waitForFocus(_ node: UIAXNode, attemptsLeft: Int, _ done: @escaping (Bool) -> Void) {
        if node.read()?.focused == true { return done(true) }
        guard attemptsLeft > 0 else { return done(false) }
        env.after(Self.focusPollStep) { [self] in
            waitForFocus(node, attemptsLeft: attemptsLeft - 1, done)
        }
    }

    private func pasteFocused(node: UIAXNode, text: String, session: UIAccessSession, reason: String,
                              finish: @escaping (UIActionResult, String) -> Void) {
        if !node.selectAllText() {
            // 改不了选区（部分网页框）：⌘A 在已聚焦的输入框里只选框里的字
            if let selectAll = UIShortcut.parse("cmd+a") { _ = env.post(selectAll) }
        }
        env.paste(text, bundleID: session.bundleID) { [env] in
            env.after(Self.pasteReadBackDelay) {
                let back = node.read()?.value as? String
                if let back, back.contains(text) {
                    finish(UIActionResult(outcome: .done(UIAccessCopy.filledByPaste), path: .paste),
                           "fallback=paste reason=\(reason) confirmed=true")
                } else if back == nil {
                    // 有的框根本不报值：粘贴大概率成功，但如实说没确认
                    finish(UIActionResult(outcome: .done(UIAccessCopy.filledUnconfirmed), path: .paste),
                           "fallback=paste reason=\(reason) confirmed=false")
                } else {
                    finish(UIActionResult(outcome: .failed(UIAccessCopy.fillFailed), path: .paste),
                           "fallback=paste reason=\(reason) confirmed=mismatch")
                }
            }
        }
    }

    // MARK: - menu

    private func menu(path: [String], session: UIAccessSession, finish: @escaping (UIActionResult, String) -> Void) {
        guard session.isValid else { return stale(.init(.sessionExpired), finish) }
        guard env.frontmostPID() == session.pid else { return stale(.init(.appChanged), finish) }
        guard let bar = session.app.menuBar() else {
            return finish(UIActionResult(outcome: .failed(UIAccessCopy.menuNotFound), path: .none), "reason=no-menubar")
        }
        switch UIMenuResolver.resolve(path: path, menuBar: bar) {
        case .failure(let e):
            let msg: String
            switch e {
            case .notFound: msg = UIAccessCopy.menuNotFound
            case .disabled: msg = UIAccessCopy.menuDisabled
            case .submenu: msg = UIAccessCopy.menuIsSubmenu
            }
            finish(UIActionResult(outcome: .failed(msg), path: .none), "reason=\(e.rawValue) depth=\(path.count)")
        case .success(let item):
            switch item.perform("AXPress") {
            case .success:
                finish(UIActionResult(outcome: .done(UIAccessCopy.menuDone), path: .menu), "depth=\(path.count)")
            case .cannotComplete:
                // 打开对话框的菜单命令（「导出…」）同样会让 App 晚回话
                finish(UIActionResult(outcome: .done(UIAccessCopy.menuDone), path: .menu),
                       "depth=\(path.count) confirmed=false")
            case .failed:
                finish(UIActionResult(outcome: .failed(UIAccessCopy.menuFailed), path: .none), "depth=\(path.count)")
            }
        }
    }

    // MARK: - shortcut

    private func shortcut(keys: String, session: UIAccessSession, finish: @escaping (UIActionResult, String) -> Void) {
        guard let sc = UIShortcut.parse(keys) else {
            return finish(UIActionResult(outcome: .failed(UIAccessCopy.badShortcut), path: .none), "reason=unparseable")
        }
        guard session.isValid else { return stale(.init(.sessionExpired), finish) }
        // 按键发给「当时的前台」：App 换了就不发，免得 cmd+w 关掉别人的窗口
        guard env.frontmostPID() == session.pid else { return stale(.init(.appChanged), finish) }
        if env.post(sc) {
            finish(UIActionResult(outcome: .done(UIAccessCopy.shortcutDone), path: .shortcut), "keys=\(sc.canonical)")
        } else {
            finish(UIActionResult(outcome: .failed(UIAccessCopy.shortcutFailed), path: .none), "keys=\(sc.canonical)")
        }
    }

    // MARK: - 日志用的名字

    static func kindName(_ a: DesktopAction) -> String {
        switch a {
        case .press: return "press"
        case .setValue: return "setValue"
        case .menu: return "menu"
        case .shortcut: return "shortcut"
        default: return "other"
        }
    }

    static func outcomeName(_ o: ActionOutcome) -> String {
        switch o {
        case .done: return "done"
        case .stoppedBeforeFinalStep: return "stopped"
        case .refused: return "refused"
        case .failed: return "failed"
        }
    }
}

struct UIStaleError: Error, Equatable {
    let reason: UIStaleReason
    init(_ reason: UIStaleReason) { self.reason = reason }
}

// MARK: - 菜单路径解析

enum UIMenuResolveError: String, Error, Equatable {
    case notFound, disabled, submenu
}

enum UIMenuResolver {

    /// 比较用的规范形：小写、压空白、去掉结尾的「…」或「...」
    static func normalize(_ s: String) -> String {
        var t = UIElementRules.clean(s, limit: 200).lowercased()
        while t.hasSuffix("…") || t.hasSuffix("...") {
            t = t.hasSuffix("…") ? String(t.dropLast()) : String(t.dropLast(3))
            t = t.trimmingCharacters(in: .whitespaces)
        }
        return t
    }

    static func matches(_ a: String, _ b: String) -> Bool {
        let na = normalize(a)
        return !na.isEmpty && na == normalize(b)
    }

    /// 在活的菜单栏上按标题路径找菜单项。与快照同样跳过苹果菜单和「服务」子菜单
    static func resolve(path: [String], menuBar: UIAXNode) -> Result<UIAXNode, UIMenuResolveError> {
        guard path.count >= 2, let bar = menuBar.read() else { return .failure(.notFound) }
        // 第 0 层：菜单栏上的顶层菜单（跳过第 0 个，苹果菜单）
        var candidates: [UIAXNode] = Array(bar.children.dropFirst())
        var current: (UIAXNode, UIAXAttributes)? = nil
        for (level, wanted) in path.enumerated() {
            if level > 0 && UISnapshotBuilder.servicesTitles.contains(normalize(wanted)) { return .failure(.notFound) }
            var found: (UIAXNode, UIAXAttributes)? = nil
            for c in candidates {
                guard let a = c.read(), let title = a.title, matches(title, wanted) else { continue }
                found = (c, a)
                break
            }
            guard let hit = found else { return .failure(.notFound) }
            current = hit
            if level < path.count - 1 {
                // 往下一层：菜单项 / 顶层菜单的孩子是 AXMenu，AXMenu 的孩子才是菜单项
                candidates = hit.1.children.flatMap { $0.read()?.children ?? [] }
            }
        }
        guard let (node, attrs) = current else { return .failure(.notFound) }
        if !attrs.children.isEmpty { return .failure(.submenu) }
        if attrs.enabled == false { return .failure(.disabled) }
        return .success(node)
    }
}

// MARK: - 真实环境

final class LiveUIActionEnvironment: UIActionEnvironment {

    func frontmostPID() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    func click(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: .left) else { return }
        down.post(tap: .cghidEventTap)
        usleep(30_000)
        up.post(tap: .cghidEventTap)
    }

    func hover(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point,
                mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    func post(_ shortcut: UIShortcut) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: false) else {
            return false
        }
        down.flags = shortcut.cgFlags
        up.flags = shortcut.cgFlags
        down.post(tap: .cghidEventTap)
        usleep(30_000)
        up.post(tap: .cghidEventTap)
        return true
    }

    func paste(_ text: String, bundleID: String, completion: @escaping () -> Void) {
        // TextInserter 的剪贴板会话只在主线程读写
        DispatchQueue.main.async {
            TextInserter.insert(text, targetBundleID: bundleID) { _ in
                UISnapshotReader.queue.async(execute: completion)
            }
        }
    }

    func after(_ seconds: Double, _ block: @escaping () -> Void) {
        UISnapshotReader.queue.asyncAfter(deadline: .now() + seconds, execute: block)
    }
}
