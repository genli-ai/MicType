import Foundation

// 桌面操作的本地安全规则：纯函数，无 I/O。
// 模型怎么回都要过这一关——提示词里的规矩只是请求，这里才是执行。
//
// 判定顺序（每一步）：拒（安全边界、聊天 App、超步数）优先于「停在最后一步之前」。
// 汇总：任何一步「拒」→ 整串拒；否则第一个「停」之前的步骤执行，停在那里；否则全部放行。

/// 整串计划的结论
enum SafetyOutcome: Equatable {
    /// 全部执行
    case allowAll
    /// 执行前 index 步（actions[0..<index]），停在第 index 步之前，把 reason 告诉用户
    case stopBefore(index: Int, reason: String)
    /// 一步都不执行
    case refuse(reason: String)

    /// 能执行的步数
    func executableCount(of plan: DesktopPlan) -> Int {
        switch self {
        case .allowAll: return plan.actions.count
        case .stopBefore(let index, _): return index
        case .refuse: return 0
        }
    }
}

/// 安全规则每一轮除了计划和快照之外要知道的事（由 DesktopAgent 按「真的执行了什么」记下，
/// 不来自模型的话，也不靠解析历史文本）
struct SafetyContext: Equatable {
    /// 这一轮附了窗口截图（截图动作 clickAt / typeText 只在这时可用）
    var hasImage = false
    /// 上一轮最后执行的一步是「点了一个搜索框、往里打了字」时，那个 App 的 bundle ID；否则 nil。
    /// 只用来放行下一轮开头单独的一下回车（模型把搜索拆成了两轮）
    var searchTypedInBundle: String? = nil
}

enum SafetyPolicy {

    // MARK: - 入口

    /// 汇总结论。snapshot = 规划时那一份前台界面（nil = 没读到：界面动作一律拒）
    /// hasImage = 这一轮附了窗口截图（截图动作 clickAt / typeText 只在这时可用）
    static func evaluate(_ plan: DesktopPlan, snapshot: UISnapshot?, hasImage: Bool = false) -> SafetyOutcome {
        evaluate(plan, snapshot: snapshot, context: SafetyContext(hasImage: hasImage))
    }

    static func evaluate(_ plan: DesktopPlan, snapshot: UISnapshot?, context: SafetyContext) -> SafetyOutcome {
        if let refusal = planLevelRefusal(plan) { return .refuse(reason: refusal) }
        let verdicts = self.verdicts(plan, snapshot: snapshot, context: context)
        if let reason = verdicts.lazy.compactMap({ verdict -> String? in
            if case .refuse(let r) = verdict { return r }
            return nil
        }).first {
            return .refuse(reason: reason)
        }
        for (index, verdict) in verdicts.enumerated() {
            if case .stopBefore(let reason) = verdict { return .stopBefore(index: index, reason: reason) }
        }
        return .allowAll
    }

    /// 逐步结论（与 plan.actions 一一对应）。超步数这种整串的问题不在这里，见 evaluate
    static func verdicts(_ plan: DesktopPlan, snapshot: UISnapshot?, hasImage: Bool = false) -> [SafetyVerdict] {
        verdicts(plan, snapshot: snapshot, context: SafetyContext(hasImage: hasImage))
    }

    static func verdicts(_ plan: DesktopPlan, snapshot: UISnapshot?, context: SafetyContext) -> [SafetyVerdict] {
        var switchedContext = false
        var out: [SafetyVerdict] = []
        for (index, action) in plan.actions.enumerated() {
            if isUIAction(action), switchedContext {
                // 快照属于切换之前的那个 App：之后的 ref / 菜单 / 快捷键都可能落到别处
                out.append(.stopBefore(reason: Copy.contextChanged))
            } else if let vision = visionVerdict(for: action, at: index, plan: plan, snapshot: snapshot,
                                                 context: context) {
                out.append(vision)
            } else {
                out.append(verdict(for: action, snapshot: snapshot, plan: plan))
            }
            if switchesContext(action) { switchedContext = true }
        }
        return out
    }

    /// 整串层面的拒：空计划、超步数
    static func planLevelRefusal(_ plan: DesktopPlan) -> String? {
        if plan.actions.isEmpty { return Copy.emptyPlan }
        if plan.actions.count > DesktopPlan.maxSteps { return Copy.tooManySteps }
        return nil
    }

    // MARK: - 单步

    static func verdict(for action: DesktopAction, snapshot: UISnapshot?,
                        plan: DesktopPlan = DesktopPlan(actions: [])) -> SafetyVerdict {
        switch action {
        case .openURL(let url):
            return isWebURL(url) ? .allow : .refuse(reason: Copy.nonWebURL)
        case .openPath(let query):
            return opensExecutable(query) ? .refuse(reason: Copy.executablePath) : .allow
        case .openApp, .openSettings, .window, .audioOutput, .media, .playSong,
             .note, .reminder, .calendarEvent, .handoffToClaude, .say:
            return .allow
        case .menu, .shortcut, .press, .setValue:
            return uiVerdict(for: action, snapshot: snapshot, plan: plan)
        case .clickAt, .typeText:
            // 截图动作要看它在计划里的位置（verdicts 里由 visionVerdict 判）；单独问就按没附截图处理
            return .refuse(reason: Copy.needsScreenshot)
        }
    }

    // MARK: - 截图动作（窗口读不到、附了截图的那一轮）

    /// 截图那一轮的规则。不归它管的动作返回 nil，交回普通规则。
    /// **clickAt 的 label 是模型自己对截图的描述**，不是 AX 从界面读到的名字——拿它查「最后一步」
    /// 词表比 AX 名字弱得多（模型可能认错、可能被截图里的字误导）。所以截图那一轮额外收紧：
    /// 回车只在「刚往一个看起来是搜索框的地方打完字」之后放行，其余一律停；打字必须跟在一次点击之后。
    static func visionVerdict(for action: DesktopAction, at index: Int, plan: DesktopPlan,
                              snapshot: UISnapshot?, context: SafetyContext) -> SafetyVerdict? {
        let hasImage = context.hasImage
        switch action {
        case .clickAt(_, _, let label):
            guard hasImage, let snapshot = snapshot else { return .refuse(reason: Copy.needsScreenshot) }
            if let refusal = boundaryRefusal(snapshot) { return .refuse(reason: refusal) }
            if SafetyLexicon.chatBundles.contains(snapshot.bundleID.lowercased()) { return .refuse(reason: Copy.chatApp) }
            let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return .refuse(reason: Copy.unknownElement) }
            if SafetyLexicon.isFinalStep(name) { return .stopBefore(reason: Copy.pressYourself(name)) }
            // 截图上的第二次点击：第一次点击多半已经换了屏（打开了列表 / 页面），第二个坐标是对着旧截图猜的。
            // 做完第一次，下一轮对着新截图再规划（contextChanged 的停 = 进入下一轮）
            if plan.actions.prefix(index).contains(where: { if case .clickAt = $0 { return true }; return false }) {
                return .stopBefore(reason: Copy.contextChanged)
            }
            return .allow
        case .typeText:
            guard hasImage, let snapshot = snapshot else { return .refuse(reason: Copy.needsScreenshot) }
            if let refusal = boundaryRefusal(snapshot) { return .refuse(reason: refusal) }
            if SafetyLexicon.chatBundles.contains(snapshot.bundleID.lowercased()) { return .refuse(reason: Copy.chatApp) }
            // 打字落在哪，只能靠这一轮前面那次点击来知道
            guard let label = clickLabel(before: index, in: plan) else { return .refuse(reason: Copy.typeNeedsClick) }
            if SafetyLexicon.looksLikePassword(label) { return .refuse(reason: Copy.secureField) }
            return .allow
        case .shortcut(let raw) where hasImage || snapshot?.windowUnreadable == true:
            guard let keys = PlanParser.normalizeShortcut(raw) else { return .refuse(reason: Copy.badShortcut) }
            let key = keys.split(separator: "+").last.map(String.init) ?? keys
            guard key == "return" else { return nil }  // 别的快捷键照普通规则
            if let snapshot = snapshot, SafetyLexicon.chatBundles.contains(snapshot.bundleID.lowercased()) {
                return .stopBefore(reason: Copy.shortcutYourself(keys))
            }
            // 看不见界面的窗口里，回车可能就是「发送 / 提交」：只放行「搜索框里打完字之后的那一下」
            if keys == "return", index >= 1, case .typeText = plan.actions[index - 1],
               let label = clickLabel(before: index - 1, in: plan), isSearchLabel(label) {
                return .allow
            }
            // 模型把「点搜索框 + 打字」和「回车」拆成了两轮：只放行这一轮开头单独的那一下，
            // 且必须还在同一个 App（上一轮真的执行过的事实，由 DesktopAgent 记下，不听模型说）
            if keys == "return", index == 0, let bundle = context.searchTypedInBundle, let snapshot = snapshot,
               snapshot.bundleID.lowercased() == bundle.lowercased() {
                return .allow
            }
            return .stopBefore(reason: Copy.shortcutYourself(keys))
        default:
            return nil
        }
    }

    /// 计划里第 index 步之前最近的一次 clickAt 的 label
    static func clickLabel(before index: Int, in plan: DesktopPlan) -> String? {
        for action in plan.actions.prefix(index).reversed() {
            if case .clickAt(_, _, let label) = action { return label }
        }
        return nil
    }

    /// 「搜索」类输入框（词表在 SafetyLexicon.searchWords，包含即算）
    static func isSearchLabel(_ label: String) -> Bool {
        SafetyLexicon.looksLikeSearch(label)
    }

    /// 安全边界（终端 / 密码管理器 / 系统授权窗口 / 隐私与安全设置）：整串拒的理由
    static func boundaryRefusal(_ snapshot: UISnapshot) -> String? {
        let bundle = snapshot.bundleID.lowercased()
        if SafetyLexicon.terminalBundles.contains(bundle) { return Copy.terminal }
        if SafetyLexicon.passwordManagerBundles.contains(bundle) { return Copy.passwords }
        if SafetyLexicon.systemDialogBundles.contains(bundle) { return Copy.systemDialog }
        if SafetyLexicon.systemSettingsBundles.contains(bundle),
           SafetyLexicon.isSensitiveSettingsArea(snapshot.windowTitle ?? "") {
            return Copy.privacySettings
        }
        return nil
    }

    private static func uiVerdict(for action: DesktopAction, snapshot: UISnapshot?,
                                  plan: DesktopPlan) -> SafetyVerdict {
        guard let snapshot = snapshot else { return .refuse(reason: Copy.noScreen) }
        let bundle = snapshot.bundleID.lowercased()

        // —— 安全边界：整串拒 ——
        if SafetyLexicon.terminalBundles.contains(bundle) { return .refuse(reason: Copy.terminal) }
        if SafetyLexicon.passwordManagerBundles.contains(bundle) { return .refuse(reason: Copy.passwords) }
        if SafetyLexicon.systemDialogBundles.contains(bundle) { return .refuse(reason: Copy.systemDialog) }
        if SafetyLexicon.systemSettingsBundles.contains(bundle) {
            if SafetyLexicon.isSensitiveSettingsArea(snapshot.windowTitle ?? "") {
                return .refuse(reason: Copy.privacySettings)
            }
            if case .press(let ref) = action, let target = element(ref, in: snapshot),
               SafetyLexicon.isSensitiveSettingsArea(target.label) {
                return .refuse(reason: Copy.privacySettings)
            }
            if case .menu(let path) = action, path.contains(where: SafetyLexicon.isSensitiveSettingsArea) {
                return .refuse(reason: Copy.privacySettings)
            }
        }

        let isChat = SafetyLexicon.chatBundles.contains(bundle)
        switch action {
        case .press(let ref), .setValue(let ref, _):
            guard let target = element(ref, in: snapshot) else { return .refuse(reason: Copy.unknownElement) }
            if target.isSecure || target.role == "AXSecureTextField" { return .refuse(reason: Copy.secureField) }
            if case .setValue = action, SafetyLexicon.looksLikePassword(target.label) {
                return .refuse(reason: Copy.secureField)
            }
            if isChat { return .refuse(reason: Copy.chatApp) }
            // 清空一个有内容的输入框：等于删掉用户写的东西，留给用户自己做
            if case .setValue(_, let text) = action, isClearing(text: text, existing: target.value) {
                return .stopBefore(reason: Copy.clearField)
            }
            if case .press = action {
                if SafetyLexicon.isFinalStep(target.label) {
                    return .stopBefore(reason: Copy.pressYourself(target.label))
                }
                // 盲区：没有名字的按钮（常见于只有图标的「发送」）。窗口里有写字的地方时一律停下——
                // 不只是最后一步：停在中间也只是让用户多按一下，放过去却可能把半封信发出去
                if target.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   hasComposer(snapshot, plan: plan) {
                    return .stopBefore(reason: Copy.unlabeledButton)
                }
            }
            return .allow

        case .menu(let path):
            if let last = path.last, SafetyLexicon.isFinalStep(last) {
                return .stopBefore(reason: Copy.pressYourself(last))
            }
            return .allow

        case .shortcut(let keys):
            return shortcutVerdict(keys, snapshot: snapshot, plan: plan, isChat: isChat)

        default:
            return .allow
        }
    }

    // MARK: - 快捷键

    private static func shortcutVerdict(_ raw: String, snapshot: UISnapshot, plan: DesktopPlan,
                                        isChat: Bool) -> SafetyVerdict {
        // 解析器已经规范过；这里再规范一次，因为 SafetyPolicy 也可能被直接喂一份手写计划
        guard let keys = PlanParser.normalizeShortcut(raw) else { return .refuse(reason: Copy.badShortcut) }
        let key = keys.split(separator: "+").last.map(String.init) ?? keys
        let bundle = snapshot.bundleID.lowercased()

        // 删除类：任何 App 里都停（Finder 的 cmd+delete = 移到废纸篓，邮件里单按 delete = 删邮件）
        if key == "delete" || key == "forwarddelete" {
            return .stopBefore(reason: Copy.shortcutYourself(keys))
        }
        // 某个 App 专有的「发送」
        if SafetyLexicon.appSendShortcuts[bundle]?.contains(keys) == true {
            return .stopBefore(reason: Copy.shortcutYourself(keys))
        }
        // 回车：聊天 App 里、或者前台像是写信 / 填表的界面里，它就是「发送 / 提交」
        if key == "return", isChat || hasComposer(snapshot, plan: plan) {
            return .stopBefore(reason: Copy.shortcutYourself(keys))
        }
        if isChat, !SafetyLexicon.chatSafeShortcuts.contains(keys) {
            return .refuse(reason: Copy.chatApp)
        }
        return .allow
    }

    // MARK: - 判据

    /// 前台像不像「写东西然后发出去」的界面：有多行输入框、有带「最后一步」名字的控件、
    /// 有密码框（登录表单里回车 = 提交）。搜索页只有一个单行框 + 搜索按钮，不算
    static func hasComposer(_ snapshot: UISnapshot, plan: DesktopPlan) -> Bool {
        snapshot.elements.contains { element in
            element.role == "AXTextArea" || element.isSecure || element.role == "AXSecureTextField"
                || SafetyLexicon.isFinalStep(element.label)
        }
    }

    /// 写进去的是空白、而框里原来有字 = 清空
    static func isClearing(text: String, existing: String?) -> Bool {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return !(existing ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func isUIAction(_ action: DesktopAction) -> Bool {
        switch action {
        case .menu, .shortcut, .press, .setValue, .clickAt, .typeText: return true
        default: return false
        }
    }

    /// 执行后前台会换成别的 App / 窗口的那些
    static func switchesContext(_ action: DesktopAction) -> Bool {
        switch action {
        case .openApp, .openURL, .openPath, .openSettings, .handoffToClaude: return true
        default: return false
        }
    }

    static func isWebURL(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    /// 打开就会执行 / 安装的东西（脚本、App、安装包、快捷方式）
    static func opensExecutable(_ query: String) -> Bool {
        var path = query.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.hasSuffix("/") { path.removeLast() }
        let ext = (path as NSString).pathExtension.lowercased()
        return SafetyLexicon.executableExtensions.contains(ext)
    }

    private static func element(_ ref: String, in snapshot: UISnapshot) -> UIElementInfo? {
        snapshot.elements.first { $0.ref == ref }
    }

    // MARK: - 话术（一句话，跟界面语言走）

    enum Copy {
        /// 屏幕上的名字是第三方写的：截短，换行抹掉，免得悬浮窗被撑破
        private static func short(_ label: String) -> String {
            let flat = label.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            return flat.count > 24 ? String(flat.prefix(24)) + "\u{2026}" : flat
        }
        static func pressYourself(_ label: String) -> String {
            let name = short(label)
            return tr("最后一步「\(name)」请你自己按", "Press \u{201C}\(name)\u{201D} yourself - I stop before the final step.")
        }
        static func shortcutYourself(_ keys: String) -> String {
            tr("最后一步（\(keys)）请你自己按", "Press \(keys) yourself - I stop before the final step.")
        }
        static var unlabeledButton: String {
            tr("这个按钮没有名字，可能是发送，请你自己按", "This button has no name and may send something, so press it yourself.")
        }
        static var contextChanged: String {
            tr("已切换窗口，接下来的操作请再说一次", "The window changed. Say the next step again.")
        }
        static var emptyPlan: String { tr("没有要做的操作", "There was nothing to do.") }
        static var tooManySteps: String {
            tr("步骤太多，一次最多 \(DesktopPlan.maxSteps) 步", "Too many steps - at most \(DesktopPlan.maxSteps) at a time.")
        }
        static var nonWebURL: String { tr("只能打开网页链接", "I can only open web links.") }
        static var executablePath: String {
            tr("不会替你打开程序、脚本或安装包", "I won't open apps, scripts or installers for you.")
        }
        static var noScreen: String { tr("读不到当前窗口，没有操作", "I couldn't read the window, so I did nothing.") }
        static var terminal: String { tr("不会在终端里操作", "I don't operate terminals.") }
        static var passwords: String { tr("不会操作密码管理器", "I don't operate password managers.") }
        static var systemDialog: String {
            tr("系统授权窗口请你自己处理", "Please handle system permission dialogs yourself.")
        }
        static var privacySettings: String {
            tr("隐私与安全设置请你自己改", "Please change privacy and security settings yourself.")
        }
        static var needsScreenshot: String {
            tr("没有截图，不能按位置点击或打字", "No screenshot, so I can't click or type by position.")
        }
        static var typeNeedsClick: String {
            tr("不确定要往哪里输入，没有操作", "I wasn't sure where to type, so I did nothing.")
        }
        static var clearField: String {
            tr("清空输入框请你自己来", "Clearing a field is up to you.")
        }
        static var secureField: String { tr("不会碰密码框", "I don't touch password fields.") }
        static var chatApp: String {
            tr("聊天软件里不替你点按或输入", "I don't click or type inside chat apps.")
        }
        static var unknownElement: String { tr("界面对不上，没有操作", "The screen didn't match, so I did nothing.") }
        static var badShortcut: String { tr("看不懂这个快捷键，没有操作", "I couldn't read that shortcut, so I did nothing.") }
    }
}
