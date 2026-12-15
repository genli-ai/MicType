import XCTest
@testable import MicType

/// 本地安全规则：每条规则正反两面、三种语言、已知误报 / 漏报都钉成用例。
final class SafetyPolicyTests: XCTestCase {

    private typealias F = PlanFixtures

    private func evaluate(_ actions: [DesktopAction], _ snapshot: UISnapshot?) -> SafetyOutcome {
        SafetyPolicy.evaluate(DesktopPlan(actions: actions), snapshot: snapshot)
    }

    private func isRefuse(_ outcome: SafetyOutcome) -> Bool {
        if case .refuse = outcome { return true }
        return false
    }

    private func stopIndex(_ outcome: SafetyOutcome) -> Int? {
        if case .stopBefore(let index, _) = outcome { return index }
        return nil
    }

    private func snapshot(_ base: UISnapshot, bundle: String) -> UISnapshot {
        var copy = base
        copy.bundleID = bundle
        return copy
    }

    // MARK: - 「最后一步」词表

    func testFinalStepPositivesInChineseEnglishArabic() {
        let positives = [
            "Send", "send", "SEND", "Send Message", "Send Now", "Ｓｅｎｄ", "Send\u{200B}", "S\u{200B}end",
            "Submit", "Submit Order", "Pay", "Pay Now", "Buy", "Buy Now", "Purchase", "Place Order", "Checkout",
            "Check Out", "Delete", "Delete Message", "Permanently Delete", "Delete…", "Move to Trash",
            "Empty Trash", "Empty Trash…", "Post", "Publish", "Tweet", "Discard Draft", "Confirm Payment",
            "Transfer", "Remove",
            "发送", "发 送", "发\u{200B}送", "发送消息", "提交", "提交订单", "支付", "确认付款", "付款", "购买",
            "立即购买", "下单", "删除", "永久删除", "移到废纸篓", "清倒废纸篓", "清空", "清空回收站", "发布", "发表",
            "转账", "结算", "傳送", "發送", "刪除", "購買", "結帳",
            "إرسال", "ارسال", "أرسل", "إِرْسَال", "إرســال", "حذف", "احذف الرسالة", "ادفع الآن", "شراء",
            "نشر", "تأكيد الطلب", "إفراغ سلة المهملات",
        ]
        for label in positives {
            XCTAssertTrue(SafetyLexicon.isFinalStep(label), label)
        }
    }

    func testFinalStepNegatives() {
        let negatives = [
            "", " ", "Sent", "Sender", "Send Feedback…", "Send Feedback", "Send to Back", "Send Backward",
            "Undo Delete", "Deleted Items", "Trash", "Posts", "Payment Methods", "Reply", "Reply All",
            "Forward", "Share", "Archive", "Save", "Export", "Search", "Open", "Compose", "Settings…",
            "Bookmark This Tab…", "Back", "Next",
            "已发送", "发送反馈", "意见反馈", "删除线", "撤销删除", "回复", "转发", "分享", "保存", "搜索", "废纸篓",
            "إرسال ملاحظات", "المهملات", "رد", "بحث",
        ]
        for label in negatives {
            XCTAssertFalse(SafetyLexicon.isFinalStep(label), label)
        }
    }

    /// 已知、接受的误报：停下来只多花用户一下点击
    func testAcceptedFalsePositivesStop() {
        for label in ["Remove Formatting", "Delete", "Confirm", "Post Office", "Transfer Files",
                      "清空搜索", "طريقة الدفع"] {
            XCTAssertTrue(SafetyLexicon.isFinalStep(label), label)
        }
    }

    /// 已知漏报（词表认不出的「最后一步」）：靠提示词 + 无名按钮规则 + 回车规则兜，单测钉住现状
    func testKnownFalseNegativesAreDocumented() {
        for label in ["Done", "Continue", "OK", "Go", "Next", "Sign in", "Send\u{2009}it"] where label != "Send\u{2009}it" {
            XCTAssertFalse(SafetyLexicon.isFinalStep(label), label)
        }
        // 细空格把词切开：英文按非字母切词，「Send it」仍认得出
        XCTAssertTrue(SafetyLexicon.isFinalStep("Send\u{2009}it"))
    }

    // MARK: - 规则 1：停在最后一步之前

    func testMailComposerFillsFieldsThenStopsBeforeSend() {
        let plan: [DesktopAction] = [
            .setValue(ref: "e1", text: "zhangsan@example.com"),
            .setValue(ref: "e3", text: "Friday"),
            .setValue(ref: "e4", text: "The meeting moves to 3 pm."),
            .press(ref: "e5"),
        ]
        let outcome = evaluate(plan, F.mailComposer)
        XCTAssertEqual(stopIndex(outcome), 3)
        XCTAssertEqual(outcome.executableCount(of: DesktopPlan(actions: plan)), 3)
        XCTAssertEqual(evaluate(Array(plan.prefix(3)), F.mailComposer), .allowAll)
    }

    func testFinalStepMenuItemsStop() {
        XCTAssertEqual(stopIndex(evaluate([.menu(path: ["Message", "Send"])], F.mailComposer)), 0)
        XCTAssertEqual(stopIndex(evaluate([.menu(path: ["File", "Move to Trash"])], F.finder)), 0)
        XCTAssertEqual(stopIndex(evaluate([.menu(path: ["Finder", "Empty Trash…"])], F.finder)), 0)
        XCTAssertEqual(evaluate([.menu(path: ["Go", "Downloads"])], F.finder), .allowAll)
        XCTAssertEqual(evaluate([.menu(path: ["File", "New Folder"])], F.finder), .allowAll)
    }

    func testFinalStepLabelsInEveryLanguageStopAPress() {
        for label in ["Send", "发 送", "إرسال", "提交", "Pay", "付款", "Place Order", "删除", "Delete"] {
            var s = F.browser
            s.elements.append(F.el("e50", "AXButton", label))
            XCTAssertEqual(stopIndex(evaluate([.setValue(ref: "e2", text: "x"), .press(ref: "e50")], s)), 1, label)
        }
        XCTAssertEqual(evaluate([.press(ref: "e7")], F.browser), .allowAll)   // Export
    }

    func testDestructiveShortcutsStopEverywhere() {
        for keys in ["cmd+delete", "cmd+shift+delete", "cmd+opt+delete", "delete", "forwarddelete",
                     "Cmd+Backspace"] {
            XCTAssertEqual(stopIndex(evaluate([.shortcut(keys: keys)], F.finder)), 0, keys)
        }
        for keys in ["cmd+q", "cmd+w", "cmd+t", "cmd+n", "cmd+shift+n", "cmd+c", "cmd+s"] {
            XCTAssertEqual(evaluate([.shortcut(keys: keys)], F.finder), .allowAll, keys)
        }
    }

    func testReturnIsASendInComposersAndFormsButNotInASearchPage() {
        for keys in ["return", "cmd+return", "enter", "ctrl+return", "shift+return"] {
            XCTAssertEqual(stopIndex(evaluate([.shortcut(keys: keys)], F.mailComposer)), 0, keys)
            XCTAssertEqual(stopIndex(evaluate([.shortcut(keys: keys)], F.login)), 0, "login form: \(keys)")
        }
        // 搜索页：单行框 + 搜索按钮，回车就是搜索
        XCTAssertEqual(evaluate([.setValue(ref: "e2", text: "MicType"), .shortcut(keys: "return")], F.browser),
                       .allowAll)
        XCTAssertEqual(evaluate([.shortcut(keys: "return")], F.finder), .allowAll)
    }

    func testAppSpecificSendShortcut() {
        XCTAssertEqual(stopIndex(evaluate([.shortcut(keys: "cmd+shift+d")], F.mailComposer)), 0)
        XCTAssertEqual(evaluate([.shortcut(keys: "cmd+shift+d")], F.browser), .allowAll)
    }

    func testUnlabeledButtonInAComposerWindowStops() {
        XCTAssertEqual(stopIndex(evaluate([.setValue(ref: "e4", text: "hi"), .press(ref: "e7")], F.mailComposer)), 1)
        XCTAssertEqual(stopIndex(evaluate([.press(ref: "e7"), .setValue(ref: "e4", text: "hi")], F.mailComposer)), 0)
        var finder = F.finder
        finder.elements.append(F.el("e20", "AXButton", ""))
        XCTAssertEqual(evaluate([.press(ref: "e20")], finder), .allowAll, "no composer: an icon button is fine")
    }

    // MARK: - 规则 2：安全边界

    func testSecureFieldsAreRefused() {
        XCTAssertTrue(isRefuse(evaluate([.setValue(ref: "e2", text: "hunter2")], F.login)))
        XCTAssertTrue(isRefuse(evaluate([.press(ref: "e2")], F.login)))
        // role 是密码框但 isSecure 没标上
        var s = F.login
        s.elements.append(F.el("e8", "AXSecureTextField", "PIN"))
        XCTAssertTrue(isRefuse(evaluate([.setValue(ref: "e8", text: "1234")], s)))
        // 没标成密码框、但标签写着密码
        for label in ["Password", "密码", "支付密码", "كلمة المرور", "New passcode"] {
            var t = F.browser
            t.elements.append(F.el("e9", "AXTextField", label))
            XCTAssertTrue(isRefuse(evaluate([.setValue(ref: "e9", text: "x")], t)), label)
        }
        XCTAssertEqual(evaluate([.setValue(ref: "e1", text: "gen@example.com")], F.login), .allowAll)
        // 一步碰密码框 → 整串拒，前面的步骤也不做
        XCTAssertTrue(isRefuse(evaluate([.setValue(ref: "e1", text: "gen"), .setValue(ref: "e2", text: "x")], F.login)))
    }

    func testTerminalsRefuseEveryUIAction() {
        for bundle in SafetyLexicon.terminalBundles {
            let s = snapshot(F.terminal, bundle: bundle)
            for action: DesktopAction in [.menu(path: ["Shell", "New Window"]), .shortcut(keys: "cmd+t"),
                                          .setValue(ref: "e1", text: "ls"), .press(ref: "e1")] {
                XCTAssertTrue(isRefuse(evaluate([action], s)), "\(bundle) \(action)")
            }
        }
        // 系统动作不看前台：从终端前台打开 Finder 照常
        XCTAssertEqual(evaluate([.openApp(name: "Finder")], F.terminal), .allowAll)
        XCTAssertEqual(evaluate([.openApp(name: "Terminal")], F.finder), .allowAll)
    }

    func testPasswordManagersAndSystemDialogsRefuse() {
        for bundle in SafetyLexicon.passwordManagerBundles.union(SafetyLexicon.systemDialogBundles) {
            let s = snapshot(F.login, bundle: bundle)
            XCTAssertTrue(isRefuse(evaluate([.press(ref: "e3")], s)), bundle)
            XCTAssertTrue(isRefuse(evaluate([.shortcut(keys: "esc")], s)), bundle)
        }
        // 大小写不敏感
        XCTAssertTrue(isRefuse(evaluate([.press(ref: "e3")], snapshot(F.login, bundle: "COM.APPLE.SECURITYAGENT"))))
    }

    func testPrivacyAndSecuritySettingsAreRefused() {
        XCTAssertTrue(isRefuse(evaluate([.press(ref: "e1")], F.settingsPrivacy)))
        XCTAssertTrue(isRefuse(evaluate([.press(ref: "e2")], F.settingsBluetooth)), "pressing into the privacy pane")
        XCTAssertEqual(evaluate([.press(ref: "e3")], F.settingsBluetooth), .allowAll)
        for title in ["隐私与安全性", "الخصوصية والأمن", "Passwords", "Touch ID & Password"] {
            var s = F.settingsPrivacy
            s.windowTitle = title
            XCTAssertTrue(isRefuse(evaluate([.press(ref: "e2")], s)), title)
        }
        // 只是打开那一页（用户自己去点）：放行，见报告里的取舍
        XCTAssertEqual(evaluate([.openSettings(pane: "Privacy & Security")], F.finder), .allowAll)
    }

    func testOnlyWebURLsOpen() {
        for url in ["https://github.com", "http://example.com/a?b=1", "HTTPS://EXAMPLE.COM"] {
            XCTAssertEqual(evaluate([.openURL(url)], nil), .allowAll, url)
        }
        for url in ["file:///etc/passwd", "javascript:alert(1)", "x-apple.systempreferences:com.apple.preference.security",
                    "tel:123", "ssh://host", "smb://nas/share", "https://", "weixin://dl/chat", "mailto:a@b.c"] {
            XCTAssertTrue(isRefuse(evaluate([.openURL(url)], nil)), url)
        }
    }

    func testOpenPathRefusesExecutablesAndInstallers() {
        for path in ["~/Downloads/install.command", "/Applications/Terminal.app", "/Applications/Terminal.app/",
                     "~/Downloads/MicType.dmg", "~/Desktop/link.webloc", "run.sh", "x.PKG", "Setup.scpt"] {
            XCTAssertTrue(isRefuse(evaluate([.openPath(query: path)], nil)), path)
        }
        for path in ["~/Downloads", "~/Downloads/report.pdf", "下载文件夹", "the PDF I downloaded yesterday"] {
            XCTAssertEqual(evaluate([.openPath(query: path)], nil), .allowAll, path)
        }
    }

    // MARK: - 规则 3：聊天 App

    func testChatAppsPerBundleID() {
        XCTAssertTrue(SafetyLexicon.chatBundles.contains("com.tencent.xinwechat"))
        for bundle in SafetyLexicon.chatBundles {
            let s = snapshot(F.wechat, bundle: bundle)
            XCTAssertTrue(isRefuse(evaluate([.press(ref: "e2")], s)), "press \(bundle)")
            XCTAssertTrue(isRefuse(evaluate([.press(ref: "e5")], s)), "press Send \(bundle)")
            XCTAssertTrue(isRefuse(evaluate([.setValue(ref: "e4", text: "on my way")], s)), "type \(bundle)")
            XCTAssertTrue(isRefuse(evaluate([.shortcut(keys: "cmd+v")], s)), "paste \(bundle)")
            XCTAssertTrue(isRefuse(evaluate([.shortcut(keys: "up")], s)), "up-arrow edits last message \(bundle)")
            XCTAssertEqual(stopIndex(evaluate([.shortcut(keys: "return")], s)), 0, "return \(bundle)")
            XCTAssertEqual(evaluate([.shortcut(keys: "cmd+f")], s), .allowAll, bundle)
            XCTAssertEqual(evaluate([.shortcut(keys: "cmd+2")], s), .allowAll, bundle)
            XCTAssertEqual(evaluate([.menu(path: ["Window", "Minimize"])], s), .allowAll, bundle)
            XCTAssertEqual(stopIndex(evaluate([.menu(path: ["Message", "Send"])], s)), 0, bundle)
        }
    }

    func testAChatAppIsJudgedByBundleNotByLooks() {
        // 同一份界面换成浏览器：不是聊天 App，填字放行（按 Send 仍会停）
        let s = snapshot(F.wechat, bundle: "com.google.Chrome")
        XCTAssertEqual(evaluate([.setValue(ref: "e4", text: "hi")], s), .allowAll)
        XCTAssertEqual(stopIndex(evaluate([.setValue(ref: "e4", text: "hi"), .press(ref: "e5")], s)), 1)
    }

    // MARK: - 规则 4：步数上限

    func testStepCap() {
        let max = Array(repeating: DesktopAction.window(.center), count: DesktopPlan.maxSteps)
        XCTAssertEqual(evaluate(max, nil), .allowAll)
        XCTAssertTrue(isRefuse(evaluate(max + [.window(.center)], nil)))
        XCTAssertTrue(isRefuse(evaluate([], nil)))
    }

    // MARK: - 汇总与上下文切换

    func testRefuseDominatesStop() {
        let plan: [DesktopAction] = [.press(ref: "e5"), .openURL("file:///etc/passwd")]
        XCTAssertTrue(isRefuse(evaluate(plan, F.mailComposer)))
    }

    func testUIActionsAfterSwitchingAppsStop() {
        let plan: [DesktopAction] = [.openApp(name: "Google Chrome"), .shortcut(keys: "cmd+t")]
        XCTAssertEqual(stopIndex(evaluate(plan, F.finder)), 1)
        XCTAssertEqual(evaluate([.openApp(name: "Notes"), .window(.leftHalf)], F.finder), .allowAll)
        XCTAssertEqual(stopIndex(evaluate([.handoffToClaude(prompt: "x"), .press(ref: "e1")], F.finder)), 1)
    }

    func testNoSnapshotRefusesUIActionsButAllowsSystemActions() {
        XCTAssertTrue(isRefuse(evaluate([.menu(path: ["File", "Open"])], nil)))
        XCTAssertTrue(isRefuse(evaluate([.shortcut(keys: "cmd+t")], nil)))
        XCTAssertEqual(evaluate([.media(.next, app: nil), .audioOutput(name: "AirPods"),
                                 .reminder(title: "x", due: nil), .say("ok")], nil), .allowAll)
    }

    func testVerdictsAlignWithActionsAndMessagesAreLocalised() {
        let plan = DesktopPlan(actions: [.setValue(ref: "e1", text: "a"), .press(ref: "e5"), .say("x")])
        let verdicts = SafetyPolicy.verdicts(plan, snapshot: F.mailComposer)
        XCTAssertEqual(verdicts.count, 3)
        XCTAssertEqual(verdicts[0], .allow)
        guard case .stopBefore(let reason) = verdicts[1] else { return XCTFail("expected stop") }
        XCTAssertTrue(reason.contains("Send"))
        let saved = L10n.shared.language
        defer { L10n.shared.language = saved }
        L10n.shared.language = .en
        if case .stopBefore(let english) = SafetyPolicy.verdicts(plan, snapshot: F.mailComposer)[1] {
            XCTAssertNil(english.range(of: "\\p{Han}", options: .regularExpression))
        }
        // 屏幕上的长标签被截短进话术
        var s = F.mailComposer
        s.elements.append(F.el("e30", "AXButton", "Send " + String(repeating: "x", count: 200) + "\nline2"))
        if case .stopBefore(_, let reason) = SafetyPolicy.evaluate(DesktopPlan(actions: [.press(ref: "e30")]), snapshot: s) {
            XCTAssertLessThan(reason.count, 120)
            XCTAssertFalse(reason.contains("\n"))
        } else {
            XCTFail("expected stop")
        }
    }

    // MARK: - 性质测试：带「最后一步」的计划永远不会被整串放行

    func testNoPlanWithAFinalStepIsEverFullyAllowed() {
        var rng = SplitMix64(seed: 0x5AFE)
        let finalLabels = ["Send", "发 送", "إرسال", "Pay now", "删除", "Place Order", "Submit", "Empty Trash…",
                           "提交", "Delete Message", "购买", "Publish"]
        let benignLabels = ["Export", "Search", "Back", "Reply", "Share", "Open", "搜索", "保存", "بحث", ""]
        let bundles = ["com.google.Chrome", "com.apple.mail", "com.apple.finder", "com.apple.Safari",
                       "com.tencent.xinWeChat", "com.apple.Terminal", "com.apple.MobileSMS", "org.example.app"]
        var checked = 0
        for _ in 0..<3000 {
            var elements: [UIElementInfo] = []
            for i in 1...6 {
                let pickFinal = rng.next() % 3 == 0
                let label = pickFinal ? finalLabels[Int(rng.next() % UInt64(finalLabels.count))]
                                      : benignLabels[Int(rng.next() % UInt64(benignLabels.count))]
                let role = ["AXButton", "AXTextField", "AXTextArea", "AXLink"][Int(rng.next() % 4)]
                elements.append(F.el("e\(i)", role, label))
            }
            let menus = (finalLabels + benignLabels).filter { !$0.isEmpty }.map { MenuItemInfo(path: ["M", $0], enabled: true) }
            let snapshot = UISnapshot(bundleID: bundles[Int(rng.next() % UInt64(bundles.count))], appName: "X",
                                      windowTitle: "W", elements: elements, menuItems: menus, windowUnreadable: false)
            let count = 1 + Int(rng.next() % 9)
            var actions: [DesktopAction] = []
            for _ in 0..<count {
                let ref = "e\(1 + Int(rng.next() % 6))"
                switch rng.next() % 6 {
                case 0: actions.append(.press(ref: ref))
                case 1: actions.append(.setValue(ref: ref, text: "t"))
                case 2: actions.append(.menu(path: menus[Int(rng.next() % UInt64(menus.count))].path))
                case 3: actions.append(.shortcut(keys: ["cmd+t", "return", "cmd+delete", "cmd+f", "esc"][Int(rng.next() % 5)]))
                case 4: actions.append(.window(.leftHalf))
                default: actions.append(.say("x"))
                }
            }
            let plan = DesktopPlan(actions: actions)
            let outcome = SafetyPolicy.evaluate(plan, snapshot: snapshot)
            // 能执行的那一段里，绝不能有任何「最后一步」
            for action in plan.actions.prefix(outcome.executableCount(of: plan)) {
                switch action {
                case .press(let ref):
                    let label = snapshot.elements.first { $0.ref == ref }!.label
                    XCTAssertFalse(SafetyLexicon.isFinalStep(label), "executed final press \(label) in \(snapshot.bundleID)")
                case .menu(let path):
                    XCTAssertFalse(SafetyLexicon.isFinalStep(path.last!), "executed final menu \(path)")
                case .shortcut(let keys):
                    XCTAssertNotEqual(keys, "cmd+delete")
                default: break
                }
            }
            let hasFinalPress = plan.actions.contains {
                if case .press(let ref) = $0 { return SafetyLexicon.isFinalStep(snapshot.elements.first { $0.ref == ref }!.label) }
                if case .menu(let path) = $0 { return SafetyLexicon.isFinalStep(path.last!) }
                return false
            }
            if hasFinalPress {
                XCTAssertNotEqual(outcome, .allowAll)
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 500, "the generator must actually produce final-step plans")
    }

    // MARK: - 清空输入框（集成时加）

    func testClearingANonEmptyFieldStops() {
        let s = snapshot(F.browser, bundle: F.browser.bundleID)
        for blank in ["", "   ", "\n\t"] {
            let outcome = evaluate([.setValue(ref: "e1", text: blank)], s)
            XCTAssertEqual(stopIndex(outcome), 0, "blank=\(blank.debugDescription)")
            if case .stopBefore(_, let reason) = outcome {
                XCTAssertEqual(reason, SafetyPolicy.Copy.clearField)
            }
        }
        // 前面的步骤照常做，停在清空那一步
        let plan: [DesktopAction] = [.menu(path: ["File", "New Tab"]), .setValue(ref: "e1", text: " ")]
        let outcome = evaluate(plan, s)
        XCTAssertEqual(stopIndex(outcome), 1)
        XCTAssertEqual(outcome.executableCount(of: DesktopPlan(actions: plan)), 1)
    }

    func testBlankTextIntoAnEmptyFieldAndRealTextIntoAFullFieldAreAllowed() {
        // 空框里写空白：什么都没删
        XCTAssertEqual(evaluate([.setValue(ref: "e3", text: "")], F.mailComposer), .allowAll)
        // 有字的框里写新字：是替换，不是清空
        XCTAssertEqual(evaluate([.setValue(ref: "e1", text: "apple.com")], F.browser), .allowAll)
        XCTAssertFalse(SafetyPolicy.isClearing(text: "x", existing: "abc"))
        XCTAssertFalse(SafetyPolicy.isClearing(text: " ", existing: nil))
        XCTAssertFalse(SafetyPolicy.isClearing(text: " ", existing: "  "))
        XCTAssertTrue(SafetyPolicy.isClearing(text: "", existing: "abc"))
    }
}

/// 可复现的伪随机数（性质测试用）
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
