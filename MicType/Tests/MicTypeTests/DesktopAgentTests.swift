import XCTest
@testable import MicType

/// 操作模式的编排：读界面 → 规划 → 安全 → 逐步执行。全部用假的依赖，同步驱动，不碰任何真 App。
final class DesktopAgentTests: XCTestCase {

    private typealias F = PlanFixtures

    /// 记账的假环境。规划与界面读取的回调可以排队自动回，也可以卡住由测试手动触发
    private final class Fake {
        var log: [String] = []
        var captureCompletion: ((DesktopAgent.Screen?) -> Void)?
        /// 第一次之后的读界面（等界面稳定时）按顺序回这些；空了就卡住
        var laterScreens: [UISnapshot?] = []
        var captures = 0
        var planCompletion: ((Result<DesktopPlan, DesktopPlanner.PlannerError>) -> Void)?
        /// 排队的规划结果（同步回）；空了就卡住等测试手动回
        var queuedPlans: [Result<DesktopPlan, DesktopPlanner.PlannerError>] = []
        var planInputs: [DesktopAgent.PlanInput] = []
        var plannedSnapshot: UISnapshot??
        var planCancelled = false
        /// 每一步的结果（按动作种类定）；默认 done
        var outcomes: [String: ActionOutcome] = [:]
        /// 不立刻回调的那一步（模拟执行中的那一刻）
        var holdKind: String?
        var heldCompletion: ((ActionOutcome) -> Void)?
        var delayed: [(TimeInterval, () -> Void)] = []
        var now: TimeInterval = 100
        /// 每执行一步，假时钟走这么多秒
        var actionSeconds: TimeInterval = 0
        var progress: [DesktopAgent.Progress] = []
        var evaluatedWithImage: [Bool] = []
        var traces: [OperateTrace] = []
        /// 播放器出声核对依次回这些（空了回 nil）
        var audioResults: [Bool?] = []
        var audioChecks: [String] = []
        /// 调用方（DictationController）在整轮期间持有 run；这里同样持有
        var run: DesktopAgent.Run?

        func run(_ action: DesktopAction, _ completion: @escaping (ActionOutcome) -> Void) {
            let kind = SystemActions.kind(action)
            log.append(kind)
            now += actionSeconds
            let outcome = outcomes[kind] ?? .done("did \(kind)")
            if holdKind == kind {
                holdKind = nil
                heldCompletion = { _ in completion(outcome) }
            } else {
                completion(outcome)
            }
        }

        /// 跑完所有挂着的延时（会顺带跑出新的延时），假时钟跟着走
        func flush(limit: Int = 100) {
            var n = 0
            while !delayed.isEmpty, n < limit {
                let (seconds, block) = delayed.removeFirst()
                now += seconds
                block()
                n += 1
            }
        }

        func deps(evaluate: @escaping (DesktopPlan, UISnapshot?, SafetyContext) -> SafetyOutcome = { SafetyPolicy.evaluate($0, snapshot: $1, context: $2) })
            -> DesktopAgent.Dependencies {
            DesktopAgent.Dependencies(
                capture: { [unowned self] _, completion in
                    self.log.append("capture")
                    self.captures += 1
                    if self.captures > 1, !self.laterScreens.isEmpty {
                        let next = self.laterScreens.removeFirst()
                        completion(next.map { self.screen($0) })
                    } else {
                        self.captureCompletion = completion
                    }
                },
                plan: { [unowned self] input, completion in
                    self.log.append("plan")
                    self.planInputs.append(input)
                    self.plannedSnapshot = .some(input.snapshot)
                    if !self.queuedPlans.isEmpty {
                        completion(self.queuedPlans.removeFirst())
                    } else {
                        self.planCompletion = completion
                    }
                    return { [unowned self] in self.planCancelled = true }
                },
                evaluate: { [unowned self] plan, snapshot, context in
                    self.log.append("evaluate")
                    self.evaluatedWithImage.append(context.hasImage)
                    return evaluate(plan, snapshot, context)
                },
                system: { [unowned self] action, completion in self.run(action, completion) },
                after: { [unowned self] seconds, block in self.delayed.append((seconds, block)) },
                clock: { [unowned self] in self.now },
                record: { [unowned self] in self.traces.append($0) },
                audioPlaying: { [unowned self] bundle, done in
                    self.audioChecks.append(bundle)
                    done(self.audioResults.isEmpty ? nil : self.audioResults.removeFirst())
                })
        }

        func screen(_ snapshot: UISnapshot) -> DesktopAgent.Screen {
            DesktopAgent.Screen(snapshot: snapshot, perform: { [unowned self] action, completion in
                self.log.append("ui:")
                self.run(action, completion)
            })
        }
    }

    private func start(_ fake: Fake, screen: UISnapshot? = F.finder, utterance: String = "do it",
                       evaluate: @escaping (DesktopPlan, UISnapshot?, SafetyContext) -> SafetyOutcome = { SafetyPolicy.evaluate($0, snapshot: $1, context: $2) })
        -> (DesktopAgent.Run, () -> DesktopAgent.Report?) {
        let run = DesktopAgent.begin(target: nil, dependencies: fake.deps(evaluate: evaluate))
        fake.run = run
        run.onProgress = { [unowned fake] in fake.progress.append($0) }
        fake.captureCompletion?(screen.map { fake.screen($0) })
        var report: DesktopAgent.Report?
        var calls = 0
        run.handle(instruction: utterance) { r in
            calls += 1
            XCTAssertEqual(calls, 1, "completion fires once")
            report = r
        }
        return (run, { report })
    }

    // MARK: - 顺序

    func testPlanSafetyThenSequentialExecution() {
        let fake = Fake()
        let (run, report) = start(fake)
        XCTAssertEqual(fake.log, ["capture", "plan"])
        XCTAssertEqual(fake.plannedSnapshot, .some(F.finder))
        XCTAssertEqual(run.state, .planning)
        fake.planCompletion?(.success(DesktopPlan(actions: [
            .openPath(query: "~/Downloads"),
            .window(.leftHalf),
        ])))
        XCTAssertEqual(fake.log, ["capture", "plan", "evaluate", "openPath", "window.leftHalf"])
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .done("did window.leftHalf"), executed: 2))
        XCTAssertEqual(run.state, .finished)
    }

    /// 2026-12-15 真机：「把 True Tone 打开」，开关已 = on，两家模型都按了（按了就关上）。已是想要的状态就不按
    func testSwitchAlreadyInTheWantedStateIsNotPressed() {
        let settings = UISnapshot(
            bundleID: "com.apple.systempreferences", appName: "System Settings", windowTitle: "Displays",
            elements: [UIElementInfo(ref: "e1", role: "AXSwitch", label: "True Tone", value: "on", isSecure: false),
                       UIElementInfo(ref: "e2", role: "AXTab", label: "Scroll & Zoom", value: "on", isSecure: false)],
            menuItems: [], windowUnreadable: false)
        let fake = Fake()
        let (_, report) = start(fake, screen: settings, utterance: "把 True Tone 打开")
        fake.planCompletion?(.success(DesktopPlan(actions: [.press(ref: "e1")], done: true)))
        XCTAssertFalse(fake.log.contains("ui:"), "\(fake.log)")
        XCTAssertEqual(report()?.outcome, .done(DesktopAgent.Copy.switchAlready("True Tone", on: true)))

        // 要关：照按
        let off = Fake()
        let (_, offReport) = start(off, screen: settings, utterance: "turn off True Tone")
        off.planCompletion?(.success(DesktopPlan(actions: [.press(ref: "e1")], done: true)))
        XCTAssertTrue(off.log.contains("ui:"), "\(off.log)")
        XCTAssertEqual(offReport()?.executed, 1)

        // 没说开还是关（「去 Scroll & Zoom」）、或按的是标签页：不管
        XCTAssertNil(DesktopAgent.Run.switchAlreadyInState(.press(ref: "e1"), snapshot: settings, utterance: "True Tone 在哪"))
        XCTAssertNil(DesktopAgent.Run.switchAlreadyInState(.press(ref: "e2"), snapshot: settings, utterance: "打开触控板滚动"))
        XCTAssertNil(SafetyLexicon.wantedSwitchState("先打开显示器设置再关掉原彩"))
        XCTAssertEqual(SafetyLexicon.wantedSwitchState("Turn  OFF night shift"), false)
    }

    func testUIActionsGoToTheScreenSystemActionsToSystem() {
        let fake = Fake()
        let (_, report) = start(fake)
        fake.planCompletion?(.success(DesktopPlan(actions: [
            .menu(path: ["File", "New Window"]),
            .window(.maximize),
        ])))
        XCTAssertEqual(Array(fake.log.dropFirst(3)), ["ui:", "menu", "window.maximize"])
        XCTAssertEqual(report()?.executed, 2)
    }

    func testPlanningWaitsForCaptureAndUsesItsSnapshot() {
        let fake = Fake()
        let run = DesktopAgent.begin(target: nil, dependencies: fake.deps())
        var report: DesktopAgent.Report?
        run.handle(instruction: "x") { report = $0 }
        XCTAssertEqual(fake.log, ["capture"], "no planning before the screen is read")
        fake.captureCompletion?(fake.screen(F.browser))
        XCTAssertEqual(fake.log, ["capture", "plan"])
        XCTAssertEqual(fake.plannedSnapshot, .some(F.browser))
        fake.planCompletion?(.success(DesktopPlan(actions: [.say("hi")])))
        XCTAssertEqual(report, DesktopAgent.Report(outcome: .done("hi"), executed: 1, spoken: true))
    }

    func testCaptureTimeoutPlansWithoutScreenAndLateCaptureIsIgnored() {
        let fake = Fake()
        let run = DesktopAgent.begin(target: nil, dependencies: fake.deps())
        run.handle(instruction: "x") { _ in }
        XCTAssertEqual(fake.delayed.count, 1)
        fake.flush()
        XCTAssertEqual(fake.log, ["capture", "plan"])
        XCTAssertEqual(fake.plannedSnapshot, .some(nil))
        fake.captureCompletion?(fake.screen(F.finder))
        XCTAssertEqual(fake.log, ["capture", "plan"], "late capture must not trigger a second plan")
    }

    func testCaptureFailureStillRunsSystemActions() {
        let fake = Fake()
        let (_, report) = start(fake, screen: nil)
        XCTAssertEqual(fake.plannedSnapshot, .some(nil))
        fake.planCompletion?(.success(DesktopPlan(actions: [.openApp(name: "Safari")])))
        XCTAssertEqual(report()?.outcome, .done("did openApp"))
    }

    // MARK: - 安全

    func testExecutableCountIsRespectedAndReasonShown() {
        let fake = Fake()
        let (_, report) = start(fake, screen: F.mailComposer)
        fake.planCompletion?(.success(DesktopPlan(actions: [
            .setValue(ref: "e1", text: "a@example.com"),
            .setValue(ref: "e4", text: "hello"),
            .press(ref: "e5"),
        ])))
        XCTAssertEqual(fake.log.filter { $0 == "setValue" || $0 == "press" }, ["setValue", "setValue"])
        guard case .stoppedBeforeFinalStep(let text)? = report()?.outcome else {
            return XCTFail("expected a stop, got \(String(describing: report()))")
        }
        XCTAssertEqual(report()?.executed, 2)
        XCTAssertTrue(text.hasPrefix(DesktopAgent.Copy.stoppedAfterWork("")), text)
    }

    func testStopAtIndexZeroExecutesNothing() {
        let fake = Fake()
        let (_, report) = start(fake, evaluate: { _, _, _ in .stopBefore(index: 0, reason: "R") })
        fake.planCompletion?(.success(DesktopPlan(actions: [.openApp(name: "A"), .openApp(name: "B")])))
        XCTAssertFalse(fake.log.contains("openApp"))
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .stoppedBeforeFinalStep("R"), executed: 0))
    }

    func testRefusalExecutesNothing() {
        let fake = Fake()
        let (_, report) = start(fake, evaluate: { _, _, _ in .refuse(reason: "no") })
        fake.planCompletion?(.success(DesktopPlan(actions: [.openApp(name: "A")])))
        XCTAssertFalse(fake.log.contains("openApp"))
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .refused("no"), executed: 0))
    }

    func testPlannerFailureIsReported() {
        let fake = Fake()
        let (_, report) = start(fake)
        fake.planCompletion?(.failure(.request("net down")))
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .failed("net down"), executed: 0))
        XCTAssertFalse(fake.log.contains("evaluate"))
    }

    // MARK: - 失败即停

    func testStopsAtFirstNonDoneOutcome() {
        let fake = Fake()
        fake.outcomes["openPath"] = .failed("nope")
        let (_, report) = start(fake)
        fake.planCompletion?(.success(DesktopPlan(actions: [
            .openApp(name: "Finder"), .openPath(query: "x"), .window(.center),
        ])))
        XCTAssertFalse(fake.log.contains("window.center"))
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .failed("nope"), executed: 2))
    }

    func testExecutorStopOrRefusalAlsoEndsTheRun() {
        let fake = Fake()
        fake.outcomes["menu"] = .refused("covered")
        let (_, report) = start(fake)
        fake.planCompletion?(.success(DesktopPlan(actions: [
            .menu(path: ["File", "New Window"]), .shortcut(keys: "cmd+t"),
        ])))
        XCTAssertFalse(fake.log.contains("shortcut"))
        XCTAssertEqual(report()?.outcome, .refused("covered"))
    }

    // MARK: - 取消与打断

    func testCancelDuringPlanningCancelsRequestAndNeverReports() {
        let fake = Fake()
        let (run, report) = start(fake)
        run.cancel()
        XCTAssertTrue(fake.planCancelled)
        XCTAssertEqual(run.state, .cancelled)
        // 取消之后迟到的回包（不该发生，但要挡住）
        fake.planCompletion?(.success(DesktopPlan(actions: [.openApp(name: "A")])))
        XCTAssertFalse(fake.log.contains("openApp"))
        XCTAssertNil(report())
    }

    func testCancelDuringExecutionStopsBeforeNextAction() {
        let fake = Fake()
        fake.holdKind = "openApp"
        let (run, report) = start(fake)
        fake.planCompletion?(.success(DesktopPlan(actions: [.openApp(name: "A"), .window(.center)])))
        XCTAssertTrue(run.isExecuting)
        run.cancel()
        fake.heldCompletion?(.done("x"))
        XCTAssertFalse(fake.log.contains("window.center"))
        XCTAssertNil(report())
    }

    func testUserInputDuringExecutionStopsBeforeNextAction() {
        let fake = Fake()
        fake.holdKind = "openApp"
        let (run, report) = start(fake)
        fake.planCompletion?(.success(DesktopPlan(actions: [.openApp(name: "A"), .window(.center)])))
        run.interrupt()
        fake.heldCompletion?(.done("x"))
        XCTAssertFalse(fake.log.contains("window.center"))
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .stoppedBeforeFinalStep(DesktopAgent.Copy.interrupted),
                                                     executed: 1))
    }

    func testUserInputDuringLastActionDoesNotSpoilSuccess() {
        let fake = Fake()
        fake.holdKind = "openApp"
        let (run, report) = start(fake)
        fake.planCompletion?(.success(DesktopPlan(actions: [.openApp(name: "A")])))
        run.interrupt()
        fake.heldCompletion?(.done("x"))
        XCTAssertEqual(report()?.outcome, .done("did openApp"))
    }

    func testUserInputDuringPlanningIsIgnored() {
        let fake = Fake()
        let (run, report) = start(fake)
        run.interrupt()
        fake.planCompletion?(.success(DesktopPlan(actions: [.openApp(name: "A"), .window(.center)])))
        XCTAssertEqual(report()?.executed, 2)
    }

    // MARK: - 多轮

    private func plan(_ actions: [DesktopAction], done: Bool) -> Result<DesktopPlan, DesktopPlanner.PlannerError> {
        .success(DesktopPlan(actions: actions, done: done))
    }

    func testTwoRoundsActLookAgainAct() {
        let fake = Fake()
        fake.queuedPlans = [
            plan([.openURL("https://github.com")], done: false),
            plan([.setValue(ref: "e2", text: "mictype")], done: true),
        ]
        fake.laterScreens = [F.browser, F.browser, F.browser]
        let (run, report) = start(fake)
        XCTAssertEqual(run.state, .settling)
        XCTAssertNil(report())
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 2)
        // 第二轮：原话、已执行记录、新的屏幕
        XCTAssertEqual(fake.planInputs[1].utterance, "do it")
        XCTAssertEqual(fake.planInputs[1].snapshot, F.browser)
        XCTAssertEqual(fake.planInputs[1].history,
                       [PlanStep(action: .openURL("https://github.com"), outcome: .done("did openURL"))])
        XCTAssertLessThanOrEqual(fake.planInputs[1].timeout, DesktopPlanner.timeout)
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .done("did setValue"), executed: 2, rounds: 2))
        XCTAssertEqual(fake.progress, [.planning(round: 1), .executing(step: 1), .looking(round: 2),
                                       .planning(round: 2), .executing(step: 2)])
        XCTAssertEqual(fake.log.filter { $0 == "evaluate" }.count, 2, "safety runs every round")
    }

    func testRoundLimit() {
        let fake = Fake()
        fake.queuedPlans = (1...DesktopAgent.maxRounds + 2).map { plan([.openApp(name: "A\($0)")], done: false) }
        fake.laterScreens = Array(repeating: F.browser, count: 60)
        let (_, report) = start(fake)
        fake.flush(limit: 1000)
        XCTAssertEqual(fake.planInputs.count, DesktopAgent.maxRounds)
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .stoppedBeforeFinalStep(DesktopAgent.Copy.roundLimit),
                                                     executed: DesktopAgent.maxRounds, rounds: DesktopAgent.maxRounds))
    }

    func testRepeatedPlanEndsTheRun() {
        let fake = Fake()
        fake.queuedPlans = [plan([.window(.leftHalf)], done: false), plan([.window(.leftHalf)], done: false)]
        fake.laterScreens = [F.finder, F.finder]
        let (_, report) = start(fake)
        fake.flush()
        XCTAssertEqual(fake.log.filter { $0 == "window.leftHalf" }.count, 1)
        XCTAssertEqual(report()?.outcome, .stoppedBeforeFinalStep(DesktopAgent.Copy.stuck))
    }

    private static let trackpad = UISnapshot(
        bundleID: "com.apple.systempreferences", appName: "System Settings", windowTitle: "Trackpad",
        elements: [UIElementInfo(ref: "e1", role: "AXTab", label: "Scroll & Zoom", value: "on", isSecure: false),
                   UIElementInfo(ref: "e2", role: "AXSwitch", label: "Natural scrolling", value: "off", isSecure: false),
                   UIElementInfo(ref: "e3", role: "AXButton", label: "Trackpad", value: nil, isSecure: false)],
        menuItems: [], windowUnreadable: false)

    /// 2026-12-15 真机：标签页已选中（= on）还去按它 → 当作已经到了，收工
    func testPressingTheTabAlreadyShowingEndsDone() {
        let fake = Fake()
        fake.queuedPlans = [plan([.openSettings(pane: "Trackpad")], done: false), plan([.press(ref: "e1")], done: false)]
        fake.laterScreens = [Self.trackpad, Self.trackpad]
        let (_, report) = start(fake, screen: F.finder, utterance: "触控板滚动方向在哪")
        fake.flush()
        XCTAssertFalse(fake.log.contains("press"), "\(fake.log)")
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .done("did openSettings"), executed: 1, rounds: 2))
    }

    /// 系统设置里原样重复：多给一轮（带「再按没用，用搜索框」的话），再重复才停
    func testRepeatInSystemSettingsGetsOneMoreRoundWithANote() {
        let fake = Fake()
        fake.queuedPlans = [plan([.press(ref: "e3")], done: false), plan([.press(ref: "e3")], done: false),
                            plan([.press(ref: "e3")], done: false)]
        fake.laterScreens = Array(repeating: Self.trackpad, count: 12)
        let (_, report) = start(fake, screen: Self.trackpad, utterance: "where is natural scrolling")
        fake.flush(limit: 1000)
        XCTAssertEqual(fake.log.filter { $0 == "press" }.count, 1)
        XCTAssertEqual(fake.planInputs.last?.notes, [DesktopAgent.Run.settingsRepeatNote])
        XCTAssertEqual(report()?.outcome, .stoppedBeforeFinalStep(DesktopAgent.Copy.stuck))
    }

    func testEmptyLaterRoundEndsCleanly() {
        let fake = Fake()
        fake.queuedPlans = [plan([.openApp(name: "Safari")], done: false), plan([], done: true)]
        fake.laterScreens = [F.browser, F.browser]
        let (_, report) = start(fake)
        fake.flush()
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .done("did openApp"), executed: 1, rounds: 2))

        let stuck = Fake()
        stuck.queuedPlans = [plan([.openApp(name: "Safari")], done: false), plan([], done: false)]
        stuck.laterScreens = [F.browser, F.browser]
        let (_, stuckReport) = start(stuck)
        stuck.flush()
        XCTAssertEqual(stuckReport()?.outcome, .stoppedBeforeFinalStep(DesktopAgent.Copy.stuck))
    }

    func testSafetyStopInALaterRoundEndsTheWholeRun() {
        let fake = Fake()
        fake.queuedPlans = [
            plan([.openApp(name: "Mail")], done: false),
            plan([.setValue(ref: "e1", text: "a@b.c"), .press(ref: "e5"), .window(.center)], done: false),
        ]
        fake.laterScreens = [F.mailComposer, F.mailComposer]
        let (_, report) = start(fake)
        fake.flush()
        XCTAssertFalse(fake.log.contains("press"))
        XCTAssertFalse(fake.log.contains("window.center"))
        guard case .stoppedBeforeFinalStep(let text)? = report()?.outcome else {
            return XCTFail("expected a stop, got \(String(describing: report()))")
        }
        XCTAssertTrue(text.hasPrefix(DesktopAgent.Copy.stoppedAfterWork("")), text)
        XCTAssertEqual(fake.planInputs.count, 2, "no third round after a stop")
    }

    func testContextChangeStopContinuesWithANewRound() {
        let fake = Fake()
        // 模型在 openApp 后面还接着写了界面动作：SafetyPolicy 停在它前面，下一轮对着新屏幕重来
        fake.queuedPlans = [
            plan([.openApp(name: "Safari"), .menu(path: ["File", "New Tab"])], done: true),
            plan([.menu(path: ["File", "New Tab"])], done: true),
        ]
        fake.laterScreens = [F.browser, F.browser]
        let (_, report) = start(fake)
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 2)
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .done("did menu"), executed: 2, rounds: 2))
    }

    func testSettleWaitsForTheNewScreen() {
        let fake = Fake()
        fake.queuedPlans = [plan([.openApp(name: "Safari")], done: false), plan([.say("ok")], done: true)]
        // 前两次读到的还是动手前的 Finder（App 还在启动），之后才换成浏览器
        fake.laterScreens = [F.finder, F.finder, F.browser, F.browser]
        let (_, report) = start(fake)
        fake.flush()
        XCTAssertEqual(fake.planInputs[1].snapshot, F.browser)
        XCTAssertEqual(report()?.rounds, 2)
    }

    // MARK: - 播放核对

    private func playPlan(done: Bool = true, expectsAudio: Bool = true) -> Result<DesktopPlan, DesktopPlanner.PlannerError> {
        .success(DesktopPlan(actions: [.press(ref: "e1")], done: done, expectsAudio: expectsAudio))
    }

    func testPlayRequestIsDoneOnlyWhenThePlayerMakesSound() {
        let fake = Fake()
        fake.queuedPlans = [playPlan()]
        fake.audioResults = [true]
        let (_, report) = start(fake, screen: F.musicPlayer, evaluate: { _, _, _ in .allowAll })
        fake.flush()
        XCTAssertEqual(fake.audioChecks, ["com.netease.163music"])
        XCTAssertEqual(report()?.outcome, .done("did press"))
    }

    func testSilentPlayerGetsOneMoreRoundWithAFactualNoteThenAnHonestFailure() {
        let fake = Fake()
        fake.queuedPlans = [playPlan(), playPlan()]
        fake.audioResults = [false, false]
        fake.laterScreens = Array(repeating: F.musicPlayer, count: 20)
        let (_, report) = start(fake, screen: F.musicPlayer, evaluate: { _, _, _ in .allowAll })
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 2)
        XCTAssertEqual(fake.planInputs[1].notes, [DesktopAgent.Run.noSoundNote])
        XCTAssertTrue(fake.planInputs[0].notes.isEmpty)
        XCTAssertEqual(report()?.outcome, .failed(DesktopAgent.Copy.playbackNotStarted), "绝不报「已点击」")
    }

    func testSilentPlayerThatStartsOnTheExtraRoundIsDone() {
        let fake = Fake()
        fake.queuedPlans = [playPlan(), playPlan()]
        fake.audioResults = [false, true]
        fake.laterScreens = Array(repeating: F.musicPlayer, count: 20)
        let (_, report) = start(fake, screen: F.musicPlayer, evaluate: { _, _, _ in .allowAll })
        fake.flush()
        XCTAssertEqual(report()?.outcome, .done("did press"))
        XCTAssertEqual(report()?.rounds, 2)
    }

    func testNoPlaybackCheckWithoutTheFlagOrOutsideAPlayer() {
        let fake = Fake()
        fake.queuedPlans = [playPlan(expectsAudio: false)]
        let (_, report) = start(fake, screen: F.musicPlayer, evaluate: { _, _, _ in .allowAll })
        fake.flush()
        XCTAssertTrue(fake.audioChecks.isEmpty)
        XCTAssertEqual(report()?.outcome, .done("did press"))

        let other = Fake()
        other.queuedPlans = [playPlan()]
        let (_, r2) = start(other, screen: F.finder, evaluate: { _, _, _ in .allowAll })
        other.flush()
        XCTAssertTrue(other.audioChecks.isEmpty, "不是在播放器窗口里动的手：不核对")
        XCTAssertEqual(r2()?.outcome, .done("did press"))
    }

    func testUnknownAudioStateKeepsTheOldDone() {
        let fake = Fake()
        fake.queuedPlans = [playPlan()]
        fake.audioResults = [nil]
        let (_, report) = start(fake, screen: F.musicPlayer, evaluate: { _, _, _ in .allowAll })
        fake.flush()
        XCTAssertEqual(report()?.outcome, .done("did press"))
    }

    func testAStaleRefReplansOnceInsteadOfEnding() {
        let fake = Fake()
        fake.outcomes["press"] = .failed(UIAccessCopy.screenChanged)
        fake.queuedPlans = [plan([.press(ref: "e1")], done: true), plan([.press(ref: "e2")], done: true),
                            plan([.press(ref: "e3")], done: true)]
        fake.laterScreens = Array(repeating: F.browser, count: 10)
        let (_, report) = start(fake, screen: F.browser)
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 2, "第一次「界面变了」重新看、重新规划；第二次就收工")
        XCTAssertEqual(report()?.outcome, .failed(UIAccessCopy.screenChanged))
    }

    func testABrowserThatStaysUnreadableEndsTheRunHonestly() {
        let fake = Fake()
        fake.queuedPlans = [plan([.openURL("https://www.google.com/search?q=riyadh")], done: false)]
        var blank = F.browser
        blank.elements = []
        blank.windowUnreadable = true
        blank.webElementCount = 0
        fake.laterScreens = Array(repeating: blank, count: 40)
        let (_, report) = start(fake, screen: F.finder)
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 1, "读不到的浏览器不再规划（也不截图）")
        XCTAssertEqual(report()?.outcome, .failed(DesktopAgent.Copy.browserUnreadable))
        XCTAssertGreaterThanOrEqual(fake.captures, Int(ScreenSettle.browserCap / ScreenSettle.interval))
    }

    func testTimeLimitStopsBeforeANewRound() {
        let fake = Fake()
        fake.actionSeconds = DesktopAgent.maxRunSeconds
        fake.queuedPlans = [plan([.openApp(name: "Safari")], done: false)]
        let (_, report) = start(fake)
        XCTAssertEqual(report()?.outcome, .stoppedBeforeFinalStep(DesktopAgent.Copy.timeLimit))
        XCTAssertEqual(fake.planInputs.count, 1)
    }

    func testLaterRoundPlanTimeoutRespectsTheRunBudget() {
        let fake = Fake()
        fake.actionSeconds = DesktopAgent.maxRunSeconds - 5
        fake.queuedPlans = [plan([.openApp(name: "Safari")], done: false)]
        fake.laterScreens = [F.browser, F.browser]
        let (_, _) = start(fake)
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 2)
        XCTAssertLessThan(fake.planInputs[1].timeout, DesktopPlanner.timeout)
        XCTAssertGreaterThanOrEqual(fake.planInputs[1].timeout, DesktopAgent.minPlanSeconds)
    }

    func testCancelWhileSettlingStopsEverything() {
        let fake = Fake()
        fake.queuedPlans = [plan([.openApp(name: "Safari")], done: false)]
        fake.laterScreens = [F.browser, F.browser]
        let (run, report) = start(fake)
        XCTAssertEqual(run.state, .settling)
        run.cancel()
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 1)
        XCTAssertNil(report())
    }

    func testUserInputWhileSettlingStopsNow() {
        let fake = Fake()
        fake.queuedPlans = [plan([.openApp(name: "Safari")], done: false)]
        fake.laterScreens = [F.browser, F.browser]
        let (run, report) = start(fake)
        run.interrupt()
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .stoppedBeforeFinalStep(DesktopAgent.Copy.interrupted),
                                                     executed: 1, rounds: 1))
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 1)
    }

    func testUserInputDuringLaterRoundPlanningStopsAndCancelsTheRequest() {
        let fake = Fake()
        fake.queuedPlans = [plan([.openApp(name: "Safari")], done: false)]
        fake.laterScreens = [F.browser, F.browser]
        let (run, report) = start(fake)
        fake.flush()
        XCTAssertEqual(run.state, .planning)
        XCTAssertEqual(run.round, 2)
        run.interrupt()
        XCTAssertTrue(fake.planCancelled)
        XCTAssertEqual(report()?.outcome, .stoppedBeforeFinalStep(DesktopAgent.Copy.interrupted))
        fake.planCompletion?(plan([.window(.center)], done: true))
        XCTAssertFalse(fake.log.contains("window.center"))
    }

    func testUserInputAtTheEndOfAContinuingRoundStops() {
        let fake = Fake()
        fake.holdKind = "openApp"
        fake.queuedPlans = [plan([.openApp(name: "Safari")], done: false)]
        let (run, report) = start(fake)
        run.interrupt()
        fake.heldCompletion?(.done("x"))
        XCTAssertEqual(report()?.outcome, .stoppedBeforeFinalStep(DesktopAgent.Copy.interrupted))
        XCTAssertEqual(fake.captures, 1, "no re-capture after the user took over")
    }

    func testProgressCaptions() {
        XCTAssertNil(DesktopAgent.Copy.progress(.planning(round: 1)))
        XCTAssertNotNil(DesktopAgent.Copy.progress(.planning(round: 2)))
        XCTAssertTrue(DesktopAgent.Copy.progress(.executing(step: 3))?.contains("3") ?? false)
        XCTAssertNotNil(DesktopAgent.Copy.progress(.looking(round: 2)))
    }

    // MARK: - 等界面稳定（纯函数）

    private typealias S = ScreenSettle

    private func sample(bundle: String? = "a", title: String? = "t", count: Int = 5,
                        unreadable: Bool = false) -> S.Sample {
        S.Sample(bundleID: bundle, windowTitle: title, elementCount: count, unreadable: unreadable)
    }

    func testSettleNeedsTwoMatchingSamples() {
        XCTAssertEqual(S.decide(baseline: nil, samples: [sample()], elapsed: 0.3, expectChange: false), .waitMore)
        XCTAssertEqual(S.decide(baseline: nil, samples: [sample(count: 3), sample(count: 5)], elapsed: 0.6,
                                expectChange: false), .waitMore)
        XCTAssertEqual(S.decide(baseline: nil, samples: [sample(count: 3), sample(), sample()], elapsed: 0.9,
                                expectChange: false), .stable)
    }

    func testSettleWaitsForAnExpectedChange() {
        let before = sample(bundle: "finder")
        XCTAssertEqual(S.decide(baseline: before, samples: [before, before], elapsed: 0.6, expectChange: true),
                       .waitMore)
        // 不期望换屏（press / menu 也可能什么都不变）：一样就是稳定
        XCTAssertEqual(S.decide(baseline: before, samples: [before, before], elapsed: 0.6, expectChange: false),
                       .stable)
        XCTAssertEqual(S.decide(baseline: before, samples: [before, sample(), sample()], elapsed: 0.9,
                                expectChange: true), .stable)
    }

    func testSettleTreatsAnEmptyReadableWindowAsLoadingAtFirst() {
        let empty = sample(count: 0)
        XCTAssertEqual(S.decide(baseline: nil, samples: [empty, empty], elapsed: 0.6, expectChange: false), .waitMore)
        XCTAssertEqual(S.decide(baseline: nil, samples: [empty, empty], elapsed: 1.2, expectChange: false), .stable)
        // 读不到的窗口（自绘）本来就是 0 个元素：不用等
        let unreadable = sample(count: 0, unreadable: true)
        XCTAssertEqual(S.decide(baseline: nil, samples: [unreadable, unreadable], elapsed: 0.6, expectChange: false),
                       .stable)
    }

    /// 系统设置的 sheet（夜览选项）2 s 后还是 0 个元素：多等到 settingsEmptyGrace
    func testSettleWaitsLongerForAnEmptySystemSettingsWindow() {
        let empty = sample(bundle: "com.apple.systempreferences", count: 0)
        XCTAssertEqual(S.decide(baseline: nil, samples: [empty, empty], elapsed: 2.1, expectChange: false), .waitMore)
        XCTAssertEqual(S.decide(baseline: nil, samples: [empty, empty], elapsed: S.settingsEmptyGrace,
                                expectChange: false), .stable, "到点了照样往下走")
        let sheet = sample(bundle: "com.apple.systempreferences", count: 5)
        XCTAssertEqual(S.decide(baseline: nil, samples: [empty, sheet, sheet], elapsed: 2.4, expectChange: false), .stable)
    }

    func testSettleGivesUpAtTheCap() {
        XCTAssertEqual(S.decide(baseline: nil, samples: [sample(count: 1), sample(count: 2)], elapsed: S.cap,
                                expectChange: false), .giveUp)
        XCTAssertEqual(S.interval, 0.3)
        XCTAssertEqual(S.cap, 2.0)
    }

    // MARK: - 默认序列化器与规则 14 一致

    func testPlannerUsesThePromptsOwnSnapshotFormat() {
        let text = DesktopPlanner.snapshotSerializer(F.login)
        XCTAssertEqual(text, PlanSnapshotText.serialize(F.login))
        XCTAssertTrue(text.contains("securefield"))
    }

    // MARK: - 排查记录（只进听写历史）

    func testTraceRecordsPlansStepsAndResultButNeverTypedText() {
        let fake = Fake()
        fake.queuedPlans = [
            plan([.openURL("https://github.com")], done: false),
            plan([.setValue(ref: "e2", text: "secret words"), .press(ref: "e3")], done: true),
        ]
        fake.laterScreens = [F.browser, F.browser, F.browser]
        _ = start(fake)
        fake.flush()
        XCTAssertEqual(fake.traces, [OperateTrace(utterance: "do it", lines: [
            "round 1: openURL \"https://github.com\" | done=false safety=allowAll",
            "  1. openURL -> done: did openURL",
            "round 2: setValue e2 AXComboBox \"Search\" chars=12; press e3 AXButton \"Google Search\" | done=true safety=allowAll",
            "  2. setValue -> done: did setValue",
            "  3. press -> done: did press",
        ], result: "done: did press")])
        XCTAssertFalse(fake.traces[0].lines.joined().contains("secret"))
    }

    func testTraceNeverCarriesFieldValues() {
        let line = OperateTraceText.round(1, plan: DesktopPlan(actions: [.press(ref: "e2"), .setValue(ref: "e1", text: "x"),
                                                                       .typeText("hunter2"), .press(ref: "e99")]),
                                          snapshot: F.login, safety: "refuse")
        XCTAssertEqual(line, "round 1: press e2 AXSecureTextField \"Password\" secure; setValue e1 AXTextField"
                       + " \"Email or username\" chars=1; typeText chars=7; press e99 (not on screen) | done=true safety=refuse")
        XCTAssertFalse(line.contains("gen@example.com"))
        XCTAssertFalse(line.contains("hunter2"))
    }

    func testCancelAfterTheUtteranceRecordsACancelledTrace() {
        let fake = Fake()
        let (run, _) = start(fake)
        run.cancel()
        XCTAssertEqual(fake.traces, [OperateTrace(utterance: "do it", lines: [], result: "cancelled")])
    }

    func testCancelBeforeTheUtteranceArrivesRecordsNothing() {
        let fake = Fake()
        let run = DesktopAgent.begin(target: nil, dependencies: fake.deps())
        fake.now += 3
        run.cancel()
        XCTAssertTrue(fake.traces.isEmpty)
        XCTAssertEqual(run.state, .cancelled)
    }

    // MARK: - 「开完再看一眼」兜底（2026-12-15 真机：开完网页就停）

    func testChainedRequestEndingOnAnOpenLooksOnceMore() {
        let fake = Fake()
        fake.queuedPlans = [
            plan([.openApp(name: "Chrome"), .openURL("https://www.youtube.com/results?search_query=lofi")], done: true),
            plan([.press(ref: "e4")], done: true),
        ]
        fake.laterScreens = [F.browser, F.browser, F.browser]
        let (_, report) = start(fake, utterance: "打开浏览器然后到YouTube上面找一个lofi放一下")
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 2)
        XCTAssertEqual(fake.planInputs[1].history.count, 2)
        XCTAssertEqual(report()?.rounds, 2)
        XCTAssertEqual(report()?.executed, 3)
    }

    /// 2026-12-15 真机：交接 Claude 后模型说 done=false，第二轮把同一段话又写进 Claude 输入框
    func testHandoffToClaudeEndsTheRun() {
        for done in [false, true] {
            let fake = Fake()
            fake.queuedPlans = [plan([.handoffToClaude(prompt: "写请假邮件，存为草稿，不要发送")], done: done),
                                plan([.setValue(ref: "e1", text: "x")], done: true)]
            fake.laterScreens = [F.browser, F.browser]
            let (_, report) = start(fake, utterance: "帮我给王老师写封邮件然后存草稿")
            fake.flush()
            XCTAssertEqual(fake.planInputs.count, 1, "done=\(done)")
            XCTAssertEqual(report()?.rounds, 1)
            XCTAssertEqual(report()?.executed, 1)
        }
    }

    func testChainedFollowUpWithNothingLeftEndsDone() {
        let fake = Fake()
        fake.queuedPlans = [plan([.openURL("https://zh.wikipedia.org/wiki/迪拜#历史")], done: true),
                            plan([], done: true)]
        fake.laterScreens = [F.browser, F.browser, F.browser]
        let (_, report) = start(fake, utterance: "打开维基百科的迪拜然后跳到历史那一段")
        fake.flush()
        XCTAssertEqual(report(), DesktopAgent.Report(outcome: .done("did openURL"), executed: 1, rounds: 2))
    }

    func testPlainOpenGetsNoExtraRound() {
        for text in ["打开下载文件夹", "open github.com", "嗯打开一下Chrome"] {
            let fake = Fake()
            fake.queuedPlans = [plan([.openApp(name: "Chrome")], done: true)]
            let (_, report) = start(fake, utterance: text)
            XCTAssertEqual(fake.planInputs.count, 1, text)
            XCTAssertEqual(report()?.rounds, 1, text)
        }
    }

    func testFollowUpOnlyOnceAndOnlyAfterAnOpen() {
        // 第二轮又以打开收尾、又说 done=true：不再追问
        let fake = Fake()
        fake.queuedPlans = [plan([.openApp(name: "Chrome")], done: true),
                            plan([.openURL("https://github.com")], done: true)]
        fake.laterScreens = [F.browser, F.browser, F.browser]
        let (_, report) = start(fake, utterance: "打开Chrome然后去GitHub")
        fake.flush()
        XCTAssertEqual(fake.planInputs.count, 2)
        XCTAssertEqual(report()?.rounds, 2)
        // 不是以打开收尾（最后一步是窗口摆放）：不追问
        let other = Fake()
        other.queuedPlans = [plan([.openApp(name: "Chrome"), .window(.leftHalf)], done: true)]
        let (_, r2) = start(other, utterance: "打开Chrome然后放到左半边")
        XCTAssertEqual(other.planInputs.count, 1)
        XCTAssertEqual(r2()?.rounds, 1)
    }

    func testChainWords() {
        XCTAssertTrue(SafetyLexicon.chainsSteps("打开Chrome然后去B站"))
        XCTAssertTrue(SafetyLexicon.chainsSteps("open github and then search mictype"))
        XCTAssertTrue(SafetyLexicon.chainsSteps("Open GitHub, then search for it"))
        XCTAssertTrue(SafetyLexicon.chainsSteps("افتح كروم ثم يوتيوب"))
        XCTAssertFalse(SafetyLexicon.chainsSteps("打开下载文件夹"))
        XCTAssertFalse(SafetyLexicon.chainsSteps("open github.com"))
    }

    // MARK: - 开了网页：等网页内容出来再算稳定

    // MARK: 截图窗口（读不到的 App）的稳定判断

    private func visionSample(_ signature: [UInt8]) -> S.Sample {
        S.Sample(bundleID: "com.netease.163music", windowTitle: nil, elementCount: 0, unreadable: true,
                 imageSignature: signature)
    }

    func testScreenshotWindowWaitsForMinimumThenComparesImages() {
        let still = [UInt8](repeating: 100, count: 128 * 91)
        var moved = still
        for i in 0..<40 { moved[i] = 200 }          // 一片区域变了（页面换了 / 转圈）
        var caret = still
        caret[500] = 180; caret[628] = 180          // 光标闪烁：两格
        let a = visionSample(still), b = visionSample(moved), c = visionSample(caret)
        // 三张一样但还没到最短等待（以前 0.8 s 就判稳定）
        XCTAssertEqual(S.decide(baseline: nil, samples: [a, a, a], elapsed: 0.8, expectChange: false), .waitMore)
        XCTAssertEqual(S.decide(baseline: nil, samples: [a, a, a], elapsed: S.visionMinWait, expectChange: false), .stable)
        // 只有两张一样不够（转圈和采样间隔对上时相邻两张也一样）
        XCTAssertEqual(S.decide(baseline: nil, samples: [b, a, a], elapsed: 2.0, expectChange: false), .waitMore)
        XCTAssertEqual(S.decide(baseline: nil, samples: [a, a], elapsed: 2.0, expectChange: false), .waitMore)
        // 画面还在变：不稳
        XCTAssertEqual(S.decide(baseline: nil, samples: [a, a, b], elapsed: 2.0, expectChange: false), .waitMore)
        // 光标闪烁不算变
        XCTAssertEqual(S.decide(baseline: nil, samples: [a, c, a], elapsed: 2.0, expectChange: false), .stable)
        // 一直在动：到 visionCap 为止（比读得到的窗口的 cap 长）
        XCTAssertEqual(S.decide(baseline: nil, samples: [a, b], elapsed: S.cap + 0.1, expectChange: false), .waitMore)
        XCTAssertEqual(S.decide(baseline: nil, samples: [a, b], elapsed: S.visionCap, expectChange: false), .giveUp)
    }

    func testVisionSignatureComparesCellsWithTolerance() {
        let a = [UInt8](repeating: 50, count: 100)
        var b = a
        b[3] = 50 + UInt8(VisionSignature.cellThreshold)        // 正好等于门槛：不算变
        XCTAssertEqual(VisionSignature.changedCells(a, b), 0)
        b[3] = 50 + UInt8(VisionSignature.cellThreshold + 1)
        XCTAssertEqual(VisionSignature.changedCells(a, b), 1)
        XCTAssertTrue(VisionSignature.same(a, b))
        for i in 0...VisionSignature.changedCellsAllowed { b[i] = 255 }
        XCTAssertFalse(VisionSignature.same(a, b))
        // 尺寸不同（换了窗口）、空的：都不算同一画面
        XCTAssertNil(VisionSignature.changedCells(a, Array(a.prefix(50))))
        XCTAssertFalse(VisionSignature.same([], []))
    }

    func testVisionSignatureOfARealImage() {
        let ctx = CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
        let white = ctx.makeImage()!
        ctx.setFillColor(gray: 0, alpha: 1); ctx.fill(CGRect(x: 300, y: 180, width: 40, height: 40))
        let dot = ctx.makeImage()!
        let s1 = VisionSignature.make(white), s2 = VisionSignature.make(dot)
        XCTAssertEqual(s1.count, 128 * 80)
        XCTAssertEqual(VisionSignature.make(white), s1, "同一画面签名一模一样")
        XCTAssertFalse(VisionSignature.same(s1, s2), "40 px 的方块（比加载转圈还大）要看得出来")
    }

    func testUnreadableBrowserWaitsForTheTreeUpToTheBrowserCap() {
        let blank = S.Sample(bundleID: "com.google.Chrome", windowTitle: nil, elementCount: 0,
                             unreadable: true, webElements: 0)
        let page = S.Sample(bundleID: "com.google.Chrome", windowTitle: "Results", elementCount: 60,
                            unreadable: false, webElements: 40)
        let base = sample(bundle: "com.microsoft.VSCode")
        // 2026-12-15 用户真机：开网页后 3.3 s 都读不到，原先拿截图凑数。现在等到 browserCap
        XCTAssertEqual(S.decide(baseline: base, samples: [blank, blank, blank], elapsed: 3.5,
                                expectChange: true, expectWeb: true), .waitMore)
        XCTAssertEqual(S.decide(baseline: base, samples: [blank, blank], elapsed: 2.0,
                                expectChange: false, expectWeb: false), .waitMore, "不开网页时也一样")
        XCTAssertNotEqual(S.decide(baseline: base, samples: [blank, blank, blank], elapsed: S.browserCap,
                                   expectChange: true, expectWeb: true), .waitMore)
        XCTAssertEqual(S.decide(baseline: base, samples: [blank, page, page, page], elapsed: 4.0,
                                expectChange: true, expectWeb: true), .stable)
        // 不是浏览器的读不到的 App：照旧（截图那条路）
        let player = S.Sample(bundleID: "com.netease.163music", windowTitle: nil, elementCount: 0, unreadable: true)
        XCTAssertEqual(S.decide(baseline: base, samples: [player, player], elapsed: 1.0,
                                expectChange: true, expectWeb: false), .stable)
    }

    func testAfterOpenURLWaitsForWebContentNotJustTheToolbar() {
        let toolbar = S.Sample(bundleID: "com.google.Chrome", windowTitle: "New Tab", elementCount: 12,
                               unreadable: false, webElements: 0)
        let page = S.Sample(bundleID: "com.google.Chrome", windowTitle: "GitHub", elementCount: 80,
                            unreadable: false, webElements: 68)
        let base = sample(bundle: "com.microsoft.VSCode")
        // 只有工具栏、两次一样：开网页之后不算稳定
        XCTAssertEqual(S.decide(baseline: base, samples: [toolbar, toolbar], elapsed: 0.6,
                                expectChange: true, expectWeb: true), .waitMore)
        // 不是开网页（比如 openApp）：照旧算稳定
        XCTAssertEqual(S.decide(baseline: base, samples: [toolbar, toolbar], elapsed: 0.6,
                                expectChange: true, expectWeb: false), .stable)
        // 网页内容出来、只两次一样：还在长，再看一次；三次一样：稳定
        XCTAssertEqual(S.decide(baseline: base, samples: [toolbar, page, page], elapsed: 1.2,
                                expectChange: true, expectWeb: true), .waitMore)
        XCTAssertEqual(S.decide(baseline: base, samples: [toolbar, page, page, page], elapsed: 1.5,
                                expectChange: true, expectWeb: true), .stable)
        // 上限：开网页时多等到 webCap，不是 cap
        XCTAssertEqual(S.decide(baseline: base, samples: [toolbar, toolbar], elapsed: S.cap + 0.1,
                                expectChange: true, expectWeb: true), .waitMore)
        // 到 webCap 还没有网页内容：不再等，拿最后一次读到的接着规划
        XCTAssertNotEqual(S.decide(baseline: base, samples: [toolbar, toolbar], elapsed: S.webCap,
                                   expectChange: true, expectWeb: true), .waitMore)
        // 2026-12-15 真机：开网页后焦点窗口一时读不到（unreadable、0 个元素）——也要等，不能当场判稳定
        let blank = S.Sample(bundleID: "com.google.Chrome", windowTitle: nil, elementCount: 0,
                             unreadable: true, webElements: 0)
        XCTAssertEqual(S.decide(baseline: base, samples: [blank, blank], elapsed: 0.9,
                                expectChange: true, expectWeb: true), .waitMore)
        XCTAssertEqual(S.decide(baseline: base, samples: [blank, page, page, page], elapsed: 1.5,
                                expectChange: true, expectWeb: true), .stable)
    }

    func testPlannerGetsTheAppContextEveryRound() {
        let fake = Fake()
        var deps = fake.deps()
        deps.appContext = { PlanFixtures.userApps }
        let run = DesktopAgent.begin(target: nil, dependencies: deps)
        fake.run = run
        fake.captureCompletion?(fake.screen(F.finder))
        run.handle(instruction: "x") { _ in }
        XCTAssertEqual(fake.planInputs.first?.apps, PlanFixtures.userApps)
    }
}
