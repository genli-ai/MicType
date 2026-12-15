import XCTest
@testable import MicType

/// 左 Option 操作模式的手势判定。左 Option 是 macOS 里最常用的修饰键之一，
/// 误触发是头号风险：这里把「什么时候绝不能触发」一条条钉死。
final class OperateGestureTests: XCTestCase {

    private let cleanDown = OperateGesture.Input.leftOptionDown(otherModifiersHeld: false, appIdle: true)

    /// 按下 → 开定时器；不是空闲态的话直接失败
    private func candidate() -> OperateGesture {
        var g = OperateGesture()
        XCTAssertEqual(g.handle(cleanDown), .startHoldTimer)
        XCTAssertEqual(g.state, .candidate)
        return g
    }

    private func active() -> OperateGesture {
        var g = candidate()
        XCTAssertEqual(g.handle(.holdTimerFired(appIdle: true)), .promote)
        XCTAssertEqual(g.state, .active)
        return g
    }

    // MARK: - 正常路径

    func testHoldAloneThenReleasePromotesAndEnds() {
        var g = active()
        XCTAssertEqual(g.handle(.leftOptionUp), .end)
        XCTAssertEqual(g.state, .idle)
    }

    func testEarlyReleaseDoesNothingVisible() {
        var g = candidate()
        XCTAssertEqual(g.handle(.leftOptionUp), .cancelHoldTimer)
        XCTAssertEqual(g.state, .idle)
        // 定时器即便已经排上队、取消晚了一步也到点了：过期的到点不能升级
        XCTAssertEqual(g.handle(.holdTimerFired(appIdle: true)), .none)
        XCTAssertEqual(g.state, .idle)
    }

    // MARK: - 0.6 s 之前被打断（keyDown / 鼠标 / 滚轮 / 别的修饰键 / 亮度音量键都喂成 otherInput）

    func testAnyOtherInputBeforeHoldCancels() {
        var g = candidate()
        XCTAssertEqual(g.handle(.otherInput), .cancelHoldTimer)
        XCTAssertEqual(g.state, .idle)
        XCTAssertEqual(g.handle(.holdTimerFired(appIdle: true)), .none)
        // 被打断之后松开：什么都没发生
        XCTAssertEqual(g.handle(.leftOptionUp), .none)
        XCTAssertEqual(g.state, .idle)
    }

    // MARK: - 根本不成为候选

    func testOtherModifierAlreadyHeldNeverBecomesCandidate() {
        var g = OperateGesture()
        XCTAssertEqual(g.handle(.leftOptionDown(otherModifiersHeld: true, appIdle: true)), .none)
        XCTAssertEqual(g.state, .idle)
        XCTAssertEqual(g.handle(.holdTimerFired(appIdle: true)), .none)
        XCTAssertEqual(g.handle(.leftOptionUp), .none)
    }

    func testBusyOrRecordingAtPressDoesNothing() {
        var g = OperateGesture()
        XCTAssertEqual(g.handle(.leftOptionDown(otherModifiersHeld: false, appIdle: false)), .none)
        XCTAssertEqual(g.state, .idle)
        XCTAssertEqual(g.handle(.leftOptionUp), .none)
    }

    /// 0.6 s 里别的入口（菜单）开了录音：到点时不再空闲 → 不升级，也不给忙碌反馈
    func testNotIdleWhenTimerFiresDoesNotPromote() {
        var g = candidate()
        XCTAssertEqual(g.handle(.holdTimerFired(appIdle: false)), .none)
        XCTAssertEqual(g.state, .idle)
        XCTAssertEqual(g.handle(.leftOptionUp), .none)
    }

    // MARK: - 升级之后

    func testStrayInputAfterPromoteStillEndsNormally() {
        var g = active()
        XCTAssertEqual(g.handle(.otherInput), .none)
        XCTAssertEqual(g.handle(.otherInput), .none)
        XCTAssertEqual(g.state, .active)
        XCTAssertEqual(g.handle(.leftOptionUp), .end)
    }

    /// Esc 取消之后：松开不再发 end
    func testResetAfterPromoteSwallowsRelease() {
        var g = active()
        XCTAssertEqual(g.handle(.reset), .none)
        XCTAssertEqual(g.state, .idle)
        XCTAssertEqual(g.handle(.leftOptionUp), .none)
    }

    func testResetWhileCandidateCancelsTimer() {
        var g = candidate()
        XCTAssertEqual(g.handle(.reset), .cancelHoldTimer)
        XCTAssertEqual(g.state, .idle)
    }

    func testRepeatedDownWhileActiveIsIgnored() {
        var g = active()
        XCTAssertEqual(g.handle(cleanDown), .none)
        XCTAssertEqual(g.state, .active)
        XCTAssertEqual(g.handle(.holdTimerFired(appIdle: true)), .none)
        XCTAssertEqual(g.handle(.leftOptionUp), .end)
    }

    // MARK: - 丢了松开沿：候选中又来一个按下

    func testSecondCleanDownWhileCandidateRestartsTimer() {
        var g = candidate()
        XCTAssertEqual(g.handle(cleanDown), .startHoldTimer)
        XCTAssertEqual(g.state, .candidate)
        XCTAssertEqual(g.handle(.holdTimerFired(appIdle: true)), .promote)
    }

    func testSecondDownWithModifierWhileCandidateCancels() {
        var g = candidate()
        XCTAssertEqual(g.handle(.leftOptionDown(otherModifiersHeld: true, appIdle: true)), .cancelHoldTimer)
        XCTAssertEqual(g.state, .idle)
    }

    /// 一轮结束之后再来一轮，状态完全干净
    func testSecondRoundAfterEnd() {
        var g = active()
        XCTAssertEqual(g.handle(.leftOptionUp), .end)
        XCTAssertEqual(g.handle(cleanDown), .startHoldTimer)
        XCTAssertEqual(g.handle(.holdTimerFired(appIdle: true)), .promote)
        XCTAssertEqual(g.handle(.leftOptionUp), .end)
    }

    func testIdleIgnoresStrayEvents() {
        var g = OperateGesture()
        XCTAssertEqual(g.handle(.otherInput), .none)
        XCTAssertEqual(g.handle(.leftOptionUp), .none)
        XCTAssertEqual(g.handle(.reset), .none)
        XCTAssertEqual(g.handle(.holdTimerFired(appIdle: true)), .none)
        XCTAssertEqual(g.state, .idle)
    }

    /// 与右 Option 的指令模式同一个按住时长
    func testHoldThresholdMatchesCommandMode() {
        XCTAssertEqual(OperateGesture.holdSeconds, 0.6, accuracy: 0.0001)
    }

    // MARK: - 左 Option 的常量（来自 HotkeyChoice）

    func testLeftOptionConstants() {
        XCTAssertEqual(HotkeyChoice.leftOption.keyCode, 58)
        XCTAssertEqual(HotkeyChoice.leftOption.deviceMask, 0x20)
        XCTAssertEqual(HotkeyChoice.rightOption.deviceMask, 0x40)
        XCTAssertEqual(HotkeyChoice.leftOption.deviceMaskPair, 0x60)
        // 热键固定右 Option：操作模式只在热键不是左 Option 时才启用
        XCTAssertNotEqual(Settings.shared.hotkey, .leftOption)
    }

    // MARK: - 免按键（mictype://operate）的静音收尾

    private typealias Stop = OperateHandsFreeStop

    func testHandsFreeWaitsForSpeechThenCancelsAfterFiveSeconds() {
        XCTAssertEqual(Stop.decide(elapsed: 0.5, speechDetected: false, quietFor: nil), .keepListening)
        XCTAssertEqual(Stop.decide(elapsed: 4.9, speechDetected: false, quietFor: nil), .keepListening)
        XCTAssertEqual(Stop.decide(elapsed: 5.0, speechDetected: false, quietFor: nil), .cancelNoSpeech)
        XCTAssertEqual(Stop.decide(elapsed: 14, speechDetected: false, quietFor: nil), .cancelNoSpeech)
    }

    func testHandsFreeFinishesAfterPauseFollowingSpeech() {
        // 说着话（刚响过）：继续
        XCTAssertEqual(Stop.decide(elapsed: 3, speechDetected: true, quietFor: 0.1), .keepListening)
        // 停顿不到 1.2 s：继续（想措辞）
        XCTAssertEqual(Stop.decide(elapsed: 3, speechDetected: true, quietFor: 1.19), .keepListening)
        XCTAssertEqual(Stop.decide(elapsed: 3, speechDetected: true, quietFor: 1.2), .finish)
        // 开口晚（第 6 秒才说）也不会被「5 秒没说话」误杀
        XCTAssertEqual(Stop.decide(elapsed: 6.5, speechDetected: true, quietFor: 0.3), .keepListening)
    }

    func testHandsFreeHardCap() {
        XCTAssertEqual(Stop.decide(elapsed: 14.9, speechDetected: true, quietFor: 0.0), .keepListening)
        XCTAssertEqual(Stop.decide(elapsed: 15, speechDetected: true, quietFor: 0.0), .finish)
        XCTAssertEqual(Stop.silenceAfterSpeech, 1.2)
        XCTAssertEqual(Stop.hardCap, 15)
        XCTAssertEqual(Stop.noSpeechTimeout, 5)
    }

    func testOperateURLMatching() {
        XCTAssertTrue(AppDelegate.isOperateURL(URL(string: "mictype://operate")!))
        XCTAssertTrue(AppDelegate.isOperateURL(URL(string: "MicType://Operate/")!))
        XCTAssertFalse(AppDelegate.isOperateURL(URL(string: "mictype://settings")!))
        XCTAssertFalse(AppDelegate.isOperateURL(URL(string: "mictype://operate/delete")!))
        XCTAssertFalse(AppDelegate.isOperateURL(URL(string: "https://operate")!))
    }

    // MARK: - 执行期间的用户输入：自己合成的事件不算

    func testOwnSyntheticEventsAreNotUserInput() {
        let me: Int64 = 4242
        XCTAssertTrue(HotkeyManager.isUserInput(type: .keyDown, sourcePID: 0, ownPID: me))
        XCTAssertTrue(HotkeyManager.isUserInput(type: .leftMouseDown, sourcePID: nil, ownPID: me))
        XCTAssertTrue(HotkeyManager.isUserInput(type: .scrollWheel, sourcePID: 99, ownPID: me))
        XCTAssertFalse(HotkeyManager.isUserInput(type: .keyDown, sourcePID: me, ownPID: me))
        XCTAssertFalse(HotkeyManager.isUserInput(type: .leftMouseDown, sourcePID: me, ownPID: me))
        XCTAssertFalse(HotkeyManager.isUserInput(type: .systemDefined, sourcePID: 0, ownPID: me))
        XCTAssertFalse(HotkeyManager.isUserInput(type: .flagsChanged, sourcePID: 0, ownPID: me))
    }
}
