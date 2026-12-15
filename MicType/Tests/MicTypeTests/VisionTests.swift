import XCTest
@testable import MicType

/// 截图兜底：什么时候截、坐标怎么换、截图动作怎么解析 / 过安全规则 / 执行。全部离线、不碰真窗口。
final class VisionTests: XCTestCase {

    private typealias F = PlanFixtures

    private static let image = VisionImage(jpeg: Data([1, 2, 3]), pixelWidth: 1280, pixelHeight: 800,
                                           windowFrame: CGRect(x: 100, y: 50, width: 1280, height: 800),
                                           pid: 4242, bundleID: "com.netease.163music")

    // MARK: - 什么时候截图

    func testOnlyUnreadableNonChatNonBoundaryWindowsAreScreenshotted() {
        XCTAssertTrue(VisionPolicy.shouldScreenshot(F.musicPlayer))
        // 读得到的 App 永远不截
        XCTAssertFalse(VisionPolicy.shouldScreenshot(F.finder))
        XCTAssertFalse(VisionPolicy.shouldScreenshot(F.browser))
        // 微信同样读不到，但永远不截
        var wechat = F.wechat
        wechat.elements = []
        wechat.windowUnreadable = true
        XCTAssertFalse(VisionPolicy.shouldScreenshot(wechat))
        // 终端 / 密码管理器 / 系统设置：读不到也不截
        for bundle in ["com.apple.Terminal", "com.1password.1password", "com.apple.systempreferences"] {
            var s = F.musicPlayer
            s.bundleID = bundle
            XCTAssertFalse(VisionPolicy.shouldScreenshot(s), bundle)
        }
        // 浏览器读不到也不截（网页是用户的私事；2026-12-15 定），本机三个都在名单里
        for bundle in ["com.google.Chrome", "com.microsoft.edgemac", "com.apple.Safari", "org.mozilla.firefox",
                       "company.thebrowser.Browser", "com.brave.Browser"] {
            var s = F.musicPlayer
            s.bundleID = bundle
            XCTAssertFalse(VisionPolicy.shouldScreenshot(s), bundle)
            XCTAssertTrue(SafetyLexicon.isBrowser(bundle), bundle)
        }
        XCTAssertFalse(SafetyLexicon.isBrowser("com.netease.163music"))
    }

    // MARK: - 坐标

    func testPixelCoordinatesMapIntoTheWindowFrame() {
        let frame = Self.image.windowFrame
        let px = Self.image.pixels
        XCTAssertEqual(VisionGeometry.screenPoint(x: 640, y: 400, pixels: px, in: frame), CGPoint(x: 740, y: 450))
        XCTAssertEqual(VisionGeometry.screenPoint(x: 320, y: 80, pixels: px, in: frame), CGPoint(x: 420, y: 130))
        // 边上的点往里收 1 pt
        XCTAssertEqual(VisionGeometry.screenPoint(x: 0, y: 0, pixels: px, in: frame), CGPoint(x: 101, y: 51))
        XCTAssertEqual(VisionGeometry.screenPoint(x: 1279, y: 799, pixels: px, in: frame), CGPoint(x: 1379, y: 849))
        // 截图之外不点
        XCTAssertNil(VisionGeometry.screenPoint(x: 1280, y: 10, pixels: px, in: frame))
        XCTAssertNil(VisionGeometry.screenPoint(x: 10, y: 800, pixels: px, in: frame))
        XCTAssertNil(VisionGeometry.screenPoint(x: 10, y: -1, pixels: px, in: frame))
        XCTAssertNil(VisionGeometry.screenPoint(x: 10, y: 10, pixels: px, in: .zero))
        XCTAssertNil(VisionGeometry.screenPoint(x: 10, y: 10, pixels: VisionPixels(width: 0, height: 0), in: frame))
    }

    /// 2026-12-15 网易云真机：截图 1280×912、窗口 1056×752 pt。OpenAI 给的「我喜欢的音乐」(113,452) 是像素，
    /// 以前按千分比换算落到 (119,340) pt 的「我的」上；按像素换算落在那一行 (93,373) pt
    func testRealNetEaseScaleLandsOnTheLikedRow() {
        let frame = CGRect(x: 347, y: 218, width: 1056, height: 752)
        let p = VisionGeometry.screenPoint(x: 113, y: 452, pixels: VisionPixels(width: 1280, height: 912), in: frame)!
        XCTAssertEqual(p.x - frame.minX, 93.2, accuracy: 0.5)
        XCTAssertEqual(p.y - frame.minY, 372.7, accuracy: 0.5)
    }

    func testScreenshotIsDownscaledToTheLongSideNeverUp() {
        XCTAssertEqual(VisionGeometry.pixelSize(frame: CGSize(width: 1920, height: 1080), scale: 2).width, 1280)
        XCTAssertEqual(VisionGeometry.pixelSize(frame: CGSize(width: 1920, height: 1080), scale: 2).height, 720)
        XCTAssertEqual(VisionGeometry.pixelSize(frame: CGSize(width: 600, height: 900), scale: 2).height, 1280)
        XCTAssertEqual(VisionGeometry.pixelSize(frame: CGSize(width: 400, height: 300), scale: 1).width, 400)
    }

    // MARK: - 解析

    func testClickAtAndTypeTextParseOnlyWithAScreenshot() throws {
        let json = #"{"actions":[{"action":"clickAt","label":"搜索","x":422.4,"y":45},{"action":"typeText","text":"晴天"}],"done":false}"#
        let plan = try PlanParser.parse(json, snapshot: F.musicPlayer, hasImage: true)
        XCTAssertEqual(plan.actions, [.clickAt(x: 422, y: 45, label: "搜索"), .typeText("晴天")])
        // 像素坐标可以超过 1000（截图宽 1280）
        let wide = #"{"actions":[{"action":"clickAt","label":"下一首","x":1200,"y":880}]}"#
        XCTAssertEqual(try PlanParser.parse(wide, snapshot: F.musicPlayer, hasImage: true,
                                            imagePixels: VisionPixels(width: 1280, height: 912)).actions,
                       [.clickAt(x: 1200, y: 880, label: "下一首")])
        XCTAssertThrowsError(try PlanParser.parse(json, snapshot: F.musicPlayer)) { error in
            XCTAssertEqual(error as? PlanParseError, .needsScreen(action: "clickAt"))
        }
    }

    func testClickAtFieldsAreStrict() {
        func rejects(_ fields: String, _ expected: PlanParseError) {
            let json = "{\"actions\":[{\"action\":\"clickAt\",\(fields)}]}"
            XCTAssertThrowsError(try PlanParser.parse(json, snapshot: F.musicPlayer, hasImage: true), fields) { error in
                XCTAssertEqual(error as? PlanParseError, expected, fields)
            }
        }
        // 边界 = 截图尺寸：出界就拒，不悄悄缩放
        rejects(#""label":"Play","x":1281,"y":10"#, .badField(action: "clickAt", field: "x"))
        XCTAssertThrowsError(try PlanParser.parse(#"{"actions":[{"action":"clickAt","label":"Play","x":100,"y":912}]}"#,
                                                  snapshot: F.musicPlayer, hasImage: true,
                                                  imagePixels: VisionPixels(width: 1280, height: 912))) { error in
            XCTAssertEqual(error as? PlanParseError, .badField(action: "clickAt", field: "y"))
        }
        rejects(#""label":"Play","x":10,"y":-3"#, .badField(action: "clickAt", field: "y"))
        rejects(#""label":"Play","x":"10","y":10"#, .badField(action: "clickAt", field: "x"))
        rejects(#""label":"Play","x":true,"y":10"#, .badField(action: "clickAt", field: "x"))
        rejects(#""label":"  ","x":10,"y":10"#, .missingField(action: "clickAt", field: "label"))
        rejects(#""x":10,"y":10"#, .missingField(action: "clickAt", field: "label"))
        XCTAssertThrowsError(try PlanParser.parse(#"{"actions":[{"action":"typeText","text":" "}]}"#,
                                                  snapshot: F.musicPlayer, hasImage: true))
    }

    // MARK: - 安全

    private func evaluate(_ actions: [DesktopAction], _ snapshot: UISnapshot = F.musicPlayer,
                          hasImage: Bool = true) -> SafetyOutcome {
        SafetyPolicy.evaluate(DesktopPlan(actions: actions), snapshot: snapshot, hasImage: hasImage)
    }

    func testSearchFlowIsAllowed() {
        for label in ["搜索音乐、歌手", "Search", "بحث"] {
            let outcome = evaluate([.clickAt(x: 420, y: 45, label: label), .typeText("晴天"), .shortcut(keys: "return")])
            XCTAssertEqual(outcome, .allowAll, label)
        }
    }

    func testReturnInAVisionWindowStopsUnlessItFollowsSearchTyping() {
        // 没打字就回车
        XCTAssertEqual(stopIndex(evaluate([.clickAt(x: 1, y: 1, label: "Search"), .shortcut(keys: "return")])), 1)
        // 往不是搜索框的地方打字之后回车（可能是评论框 = 发出去）
        XCTAssertEqual(stopIndex(evaluate([.clickAt(x: 1, y: 1, label: "评论"), .typeText("好听"),
                                           .shortcut(keys: "return")])), 2)
        // 单独一个回车
        XCTAssertEqual(stopIndex(evaluate([.shortcut(keys: "return")])), 0)
        // 读不到的窗口里即使没附截图，回车也停
        XCTAssertEqual(stopIndex(evaluate([.shortcut(keys: "return")], hasImage: false)), 0)
        // 别的快捷键照普通规则
        XCTAssertEqual(evaluate([.shortcut(keys: "cmd+f")]), .allowAll)
    }

    func testFinalStepClickLabelsStop() {
        for label in ["发送", "Send", "支付", "Delete", "إرسال"] {
            let outcome = evaluate([.clickAt(x: 300, y: 300, label: "评论框"), .typeText("x"),
                                    .clickAt(x: 900, y: 900, label: label)])
            XCTAssertEqual(stopIndex(outcome), 2, label)
        }
        XCTAssertEqual(evaluate([.clickAt(x: 500, y: 940, label: "暂停")]), .allowAll)
    }

    func testTypingIntoPasswordOrUnknownTargetIsRefused() {
        XCTAssertTrue(isRefuse(evaluate([.clickAt(x: 1, y: 1, label: "Password"), .typeText("x")])))
        XCTAssertTrue(isRefuse(evaluate([.clickAt(x: 1, y: 1, label: "密码"), .typeText("x")])))
        // 前面没有点击：不知道光标在哪
        XCTAssertEqual(evaluate([.typeText("x")]), .refuse(reason: SafetyPolicy.Copy.typeNeedsClick))
    }

    func testVisionActionsNeedAScreenshotAndNeverRunInChatOrTerminal() {
        XCTAssertEqual(evaluate([.clickAt(x: 1, y: 1, label: "Play")], hasImage: false),
                       .refuse(reason: SafetyPolicy.Copy.needsScreenshot))
        XCTAssertTrue(isRefuse(SafetyPolicy.evaluate(DesktopPlan(actions: [.clickAt(x: 1, y: 1, label: "Play")]),
                                                     snapshot: nil, hasImage: true)))
        var wechat = F.wechat
        wechat.windowUnreadable = true
        XCTAssertEqual(evaluate([.clickAt(x: 1, y: 1, label: "Zhang San")], wechat),
                       .refuse(reason: SafetyPolicy.Copy.chatApp))
        XCTAssertEqual(evaluate([.clickAt(x: 1, y: 1, label: "shell")], F.terminal),
                       .refuse(reason: SafetyPolicy.Copy.terminal))
        // 换屏之后的截图动作：坐标属于旧截图
        XCTAssertEqual(stopIndex(evaluate([.openApp(name: "Music"), .clickAt(x: 1, y: 1, label: "Play")])), 1)
    }

    private func stopIndex(_ outcome: SafetyOutcome) -> Int? {
        if case .stopBefore(let index, _) = outcome { return index }
        return nil
    }

    private func isRefuse(_ outcome: SafetyOutcome) -> Bool {
        if case .refuse = outcome { return true }
        return false
    }

    // MARK: - 执行

    func testClickMapsToScreenPointWhenTheAppIsStillInFront() {
        let env = FakeActionEnv()
        env.frontmost = 4242
        var outcome: ActionOutcome?
        VisionExecutor(environment: env).perform(.clickAt(x: 640, y: 400, label: "Play"), image: Self.image) { outcome = $0 }
        XCTAssertEqual(env.clicks, [CGPoint(x: 740, y: 450)])
        XCTAssertEqual(outcome, .done(VisionCopy.clicked))
        // 先悬停在同一点、再按（网易云封面上的 ▶ 悬停才出现）
        XCTAssertEqual(env.hovers, [CGPoint(x: 740, y: 450)])
        XCTAssertEqual(env.mouseLog, ["hover", "click"])
    }

    func testNoClickWhenTheAppLeftTheFrontDuringTheHover() {
        final class LeavingEnv: UIActionEnvironment {
            var front: pid_t = 4242
            var clicks: [CGPoint] = []
            func frontmostPID() -> pid_t? { front }
            func click(at point: CGPoint) { clicks.append(point) }
            func hover(at point: CGPoint) { front = 1 }     // 悬停期间用户切走了
            func post(_ shortcut: UIShortcut) -> Bool { true }
            func paste(_ text: String, bundleID: String, completion: @escaping () -> Void) { completion() }
            func after(_ seconds: Double, _ block: @escaping () -> Void) { block() }
        }
        let env = LeavingEnv()
        var outcome: ActionOutcome?
        VisionExecutor(environment: env).perform(.clickAt(x: 640, y: 400, label: "Play"), image: Self.image) { outcome = $0 }
        XCTAssertTrue(env.clicks.isEmpty)
        XCTAssertEqual(outcome, .failed(UIAccessCopy.screenChanged))
    }

    func testNothingHappensWhenAnotherAppCameToTheFront() {
        let env = FakeActionEnv()
        env.frontmost = 1
        var outcome: ActionOutcome?
        let executor = VisionExecutor(environment: env)
        executor.perform(.clickAt(x: 500, y: 500, label: "Play"), image: Self.image) { outcome = $0 }
        executor.perform(.typeText("x"), image: Self.image) { outcome = $0 }
        XCTAssertTrue(env.clicks.isEmpty)
        XCTAssertTrue(env.pastes.isEmpty)
        XCTAssertEqual(outcome, .failed(UIAccessCopy.screenChanged))
    }

    func testTypeTextPastesWithoutReturn() {
        let env = FakeActionEnv()
        env.frontmost = 4242
        var outcome: ActionOutcome?
        VisionExecutor(environment: env).perform(.typeText("晴天"), image: Self.image) { outcome = $0 }
        XCTAssertEqual(env.pastes, ["晴天"])
        XCTAssertTrue(env.shortcuts.isEmpty, "typing never presses Return")
        XCTAssertEqual(outcome, .done(VisionCopy.typed))
    }

    // MARK: - 编排：截图进规划、进安全、截图动作走这一屏

    func testOrchestratorPassesTheScreenshotAndRoutesVisionActionsToTheScreen() {
        var inputs: [DesktopAgent.PlanInput] = []
        var evaluatedWithImage: [Bool] = []
        var performed: [DesktopAction] = []
        let deps = DesktopAgent.Dependencies(
            capture: { _, completion in
                completion(DesktopAgent.Screen(snapshot: F.musicPlayer, perform: { action, done in
                    performed.append(action)
                    done(.done("ok"))
                }, image: Self.image))
            },
            plan: { input, completion in
                inputs.append(input)
                completion(.success(DesktopPlan(actions: [.clickAt(x: 420, y: 45, label: "搜索"), .typeText("晴天"),
                                                          .shortcut(keys: "return")], done: true)))
                return {}
            },
            evaluate: { plan, snapshot, context in
                evaluatedWithImage.append(context.hasImage)
                return SafetyPolicy.evaluate(plan, snapshot: snapshot, context: context)
            },
            system: { _, done in done(.failed("unexpected")) },
            after: { _, block in block() })
        let run = DesktopAgent.begin(target: nil, dependencies: deps)
        var report: DesktopAgent.Report?
        run.handle(instruction: "搜索晴天") { report = $0 }
        XCTAssertEqual(inputs.first?.image, Self.image)
        XCTAssertEqual(evaluatedWithImage, [true])
        XCTAssertEqual(performed, [.clickAt(x: 420, y: 45, label: "搜索"), .typeText("晴天"), .shortcut(keys: "return")])
        XCTAssertEqual(report?.outcome, .done("ok"))
    }

    func testMissingPermissionIsSaidPlainlyWhenNothingGotDone() {
        func run(_ reply: DesktopPlan) -> DesktopAgent.Report? {
            let deps = DesktopAgent.Dependencies(
                capture: { _, completion in
                    completion(DesktopAgent.Screen(snapshot: F.musicPlayer, perform: { _, done in done(.done("ok")) },
                                                   image: nil, visionBlocked: true))
                },
                plan: { input, completion in
                    XCTAssertNil(input.image)
                    completion(.success(reply))
                    return {}
                },
                evaluate: { SafetyPolicy.evaluate($0, snapshot: $1, context: $2) },
                system: { _, done in done(.done("did it")) },
                after: { _, block in block() })
            let agent = DesktopAgent.begin(target: nil, dependencies: deps)
            var report: DesktopAgent.Report?
            agent.handle(instruction: "x") { report = $0 }
            withExtendedLifetime(agent) {}
            return report
        }
        // 模型只能说一句「看不见」：换成去哪开权限的那一句
        XCTAssertEqual(run(DesktopPlan(actions: [.say("I can't see the window")]))?.outcome,
                       .refused(VisionCopy.noPermission))
        // 菜单 / 系统动作照样办成了：不打扰
        XCTAssertEqual(run(DesktopPlan(actions: [.media(.next, app: nil)]))?.outcome, .done("did it"))
    }

    // MARK: - 搜索被拆成两轮：下一轮开头单独的回车

    private func secondRound(_ actions: [DesktopAction], typedIn bundle: String?,
                             _ snapshot: UISnapshot = F.musicPlayer) -> SafetyOutcome {
        SafetyPolicy.evaluate(DesktopPlan(actions: actions), snapshot: snapshot,
                              context: SafetyContext(hasImage: true, searchTypedInBundle: bundle))
    }

    func testLoneReturnAfterSearchTypingInTheSameAppIsAllowed() {
        XCTAssertEqual(secondRound([.shortcut(keys: "return")], typedIn: F.musicPlayer.bundleID), .allowAll)
        // 大小写不同的 bundle 也是同一个 App
        XCTAssertEqual(secondRound([.shortcut(keys: "return")], typedIn: F.musicPlayer.bundleID.uppercased()), .allowAll)
    }

    func testLoneReturnStillStopsOtherwise() {
        // 上一轮没在搜索框打字
        XCTAssertEqual(stopIndex(secondRound([.shortcut(keys: "return")], typedIn: nil)), 0)
        // 换了 App
        XCTAssertEqual(stopIndex(secondRound([.shortcut(keys: "return")], typedIn: "com.other.app")), 0)
        // 中间隔了别的动作：回车不再是这一轮的第一步
        XCTAssertEqual(stopIndex(secondRound([.clickAt(x: 1, y: 1, label: "Play"), .shortcut(keys: "return")],
                                             typedIn: F.musicPlayer.bundleID)), 1)
        // 带修饰键的回车（cmd+return 常是「发送」）不算
        XCTAssertEqual(stopIndex(secondRound([.shortcut(keys: "cmd+return")], typedIn: F.musicPlayer.bundleID)), 0)
        // 聊天 App 永远停
        var wechat = F.wechat
        wechat.windowUnreadable = true
        XCTAssertEqual(stopIndex(secondRound([.shortcut(keys: "return")], typedIn: wechat.bundleID, wechat)), 0)
    }

    func testSearchTypingFactComesFromWhatWasExecuted() {
        typealias A = DesktopAgent.Run
        let search: [DesktopAction] = [.clickAt(x: 420, y: 45, label: "搜索音乐"), .typeText("晴天")]
        XCTAssertEqual(A.searchTypingBundle(executed: search, plan: DesktopPlan(actions: search),
                                            snapshot: F.musicPlayer), F.musicPlayer.bundleID)
        // 打字进的不是搜索框
        let comment: [DesktopAction] = [.clickAt(x: 1, y: 1, label: "评论"), .typeText("好听")]
        XCTAssertNil(A.searchTypingBundle(executed: comment, plan: DesktopPlan(actions: comment), snapshot: F.musicPlayer))
        // 打字之后又做了别的
        let after = search + [.media(.pause, app: nil)]
        XCTAssertNil(A.searchTypingBundle(executed: after, plan: DesktopPlan(actions: after), snapshot: F.musicPlayer))
        // 计划里有，但没执行到（被停在 typeText 之前）
        XCTAssertNil(A.searchTypingBundle(executed: Array(search.prefix(1)), plan: DesktopPlan(actions: search),
                                          snapshot: F.musicPlayer))
        XCTAssertNil(A.searchTypingBundle(executed: search, plan: DesktopPlan(actions: search), snapshot: nil))
    }

    /// 两轮：第一轮点搜索框 + 打字（done=false），第二轮只回一个回车
    private func runSplitSearch(first: [DesktopAction], secondScreen: UISnapshot = F.musicPlayer)
        -> (performed: [DesktopAction], contexts: [SafetyContext], report: DesktopAgent.Report?) {
        var performed: [DesktopAction] = []
        var contexts: [SafetyContext] = []
        var captures = 0
        var plans = [DesktopPlan(actions: first, done: false),
                     DesktopPlan(actions: [.shortcut(keys: "return")], done: true)]
        let deps = DesktopAgent.Dependencies(
            capture: { _, completion in
                captures += 1
                let snapshot = captures == 1 ? F.musicPlayer : secondScreen
                completion(DesktopAgent.Screen(snapshot: snapshot, perform: { action, done in
                    performed.append(action)
                    done(.done("ok"))
                }, image: Self.image))
            },
            plan: { _, completion in
                completion(.success(plans.removeFirst()))
                return {}
            },
            evaluate: { plan, snapshot, context in
                contexts.append(context)
                return SafetyPolicy.evaluate(plan, snapshot: snapshot, context: context)
            },
            system: { _, done in done(.done("did it")) },
            after: { _, block in block() })
        let run = DesktopAgent.begin(target: nil, dependencies: deps)
        var report: DesktopAgent.Report?
        run.handle(instruction: "搜索晴天") { report = $0 }
        withExtendedLifetime(run) {}
        return (performed, contexts, report)
    }

    func testOrchestratorAllowsTheSplitSearchReturn() {
        let r = runSplitSearch(first: [.clickAt(x: 420, y: 45, label: "Search"), .typeText("晴天")])
        XCTAssertEqual(r.contexts.map(\.searchTypedInBundle), [nil, F.musicPlayer.bundleID])
        XCTAssertEqual(r.performed.last, .shortcut(keys: "return"))
        XCTAssertEqual(r.report?.rounds, 2)
        XCTAssertEqual(r.report?.outcome, .done("ok"))
    }

    func testOrchestratorStillStopsTheSplitReturnOtherwise() {
        // 打字进的是评论框
        var r = runSplitSearch(first: [.clickAt(x: 1, y: 1, label: "评论"), .typeText("好听")])
        XCTAssertFalse(r.performed.contains(.shortcut(keys: "return")))
        XCTAssertEqual(r.contexts.last?.searchTypedInBundle, nil)
        // 第二轮已经是别的 App
        var other = F.musicPlayer
        other.bundleID = "com.other.player"
        r = runSplitSearch(first: [.clickAt(x: 420, y: 45, label: "Search"), .typeText("晴天")], secondScreen: other)
        XCTAssertFalse(r.performed.contains(.shortcut(keys: "return")))
        // 打字之后还做了别的
        r = runSplitSearch(first: [.clickAt(x: 420, y: 45, label: "Search"), .typeText("晴天"), .media(.pause, app: nil)])
        XCTAssertFalse(r.performed.contains(.shortcut(keys: "return")))
        XCTAssertEqual(r.contexts.last?.searchTypedInBundle, nil)
    }

    // MARK: - 截图上的第二次点击对着旧截图：做完第一次，下一轮再看

    func testSecondClickInOneRoundWaitsForAFreshScreenshot() {
        let outcome = evaluate([.clickAt(x: 35, y: 91, label: "推荐"), .clickAt(x: 400, y: 140, label: "推荐歌曲")])
        XCTAssertEqual(outcome, .stopBefore(index: 1, reason: SafetyPolicy.Copy.contextChanged))
        // 搜索那一套（点 + 打字 + 回车）不受影响
        XCTAssertEqual(evaluate([.clickAt(x: 1, y: 1, label: "Search"), .typeText("x"), .shortcut(keys: "return")]),
                       .allowAll)
    }

    /// 2026-12-15 真机：Chrome 主窗口前面挂着整屏宽的细长层 0 窗口，原先截到的是 1920×81 那条
    func testPickWindowSkipsBarStrips() {
        let chrome: [(CGWindowID, CGRect)] = [
            (1, CGRect(x: 0, y: 0, width: 1920, height: 41)),
            (2, CGRect(x: 0, y: 41, width: 1920, height: 81)),
            (3, CGRect(x: 0, y: 0, width: 1920, height: 158)),
            (4, CGRect(x: 0, y: 122, width: 1920, height: 958)),
        ]
        XCTAssertEqual(VisionCapture.pickWindow(chrome)?.0, 4)
        // 前面一扇正常的小窗口（对话框）照样先挑它
        XCTAssertEqual(VisionCapture.pickWindow([(9, CGRect(x: 0, y: 0, width: 400, height: 300))] + chrome)?.0, 9)
        // 全是长条：退回第一扇够大的
        XCTAssertEqual(VisionCapture.pickWindow(Array(chrome.prefix(3)))?.0, 2)
        XCTAssertNil(VisionCapture.pickWindow([(1, CGRect(x: 0, y: 0, width: 1920, height: 41))]))
    }
}
