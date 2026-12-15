import XCTest
@testable import MicType

/// 预热器的决策 + 文案长度预算。不碰任何真 App（决策是纯函数）。
final class UIAccessPrewarmerTests: XCTestCase {

    func testDecisionTable() {
        typealias P = UIAccessPrewarmer
        XCTAssertEqual(P.decide(isSelf: true, chromiumFamily: true, manualSettable: true, interactiveCount: 0),
                       .skip("self"))
        XCTAssertEqual(P.decide(isSelf: false, chromiumFamily: false, manualSettable: false, interactiveCount: 0),
                       .skip("not-chromium"), "原生 App 不发：AXEnhancedUserInterface 对它们只有副作用")
        XCTAssertEqual(P.decide(isSelf: false, chromiumFamily: true, manualSettable: false, interactiveCount: nil),
                       .skip("no-window"))
        XCTAssertEqual(P.decide(isSelf: false, chromiumFamily: true, manualSettable: true, interactiveCount: 40),
                       .skip("tree-ready"))
        // Chrome：工具栏总有十来个元素，数不出网页树开没开——一律发
        XCTAssertEqual(P.decide(isSelf: false, chromiumFamily: true, manualSettable: false, interactiveCount: 12),
                       .send(.enhancedUserInterface))
        // Electron：只发没有副作用的 AXManualAccessibility
        XCTAssertEqual(P.decide(isSelf: false, chromiumFamily: true, manualSettable: true, interactiveCount: 0),
                       .send(.manualAccessibility))
        // Chrome / Edge：只认 AXEnhancedUserInterface
        XCTAssertEqual(P.decide(isSelf: false, chromiumFamily: true, manualSettable: false, interactiveCount: 3),
                       .send(.enhancedUserInterface))
    }

    /// 刚被叫起来的 Chrome：头几次没窗口、设属性失败——要接着试，设上就停
    private final class ColdChrome: UIPrewarmEnvironment {
        var counts: [Int?]
        var setResults: [Bool]
        var sets = 0
        var touches = 0
        init(counts: [Int?], setResults: [Bool]) { self.counts = counts; self.setResults = setResults }
        func isChromiumFamily(bundleURL: URL) -> Bool { true }
        func supportsManualAccessibility(pid: pid_t) -> Bool { false }
        func touchRole(pid: pid_t) { touches += 1 }
        func quickInteractiveCount(pid: pid_t) -> Int? { counts.isEmpty ? 0 : counts.removeFirst() }
        func setAttribute(_ name: String, pid: pid_t) -> Bool {
            sets += 1
            return setResults.isEmpty ? true : setResults.removeFirst()
        }
        func after(_ seconds: Double, _ block: @escaping () -> Void) { block() }
    }

    private func drain() {
        // 活儿在 UIAccess 队列上：排一个空活等它做完
        UISnapshotReader.queue.sync {}
    }

    func testColdChromeIsRetriedUntilTheAttributeSticks() {
        let env = ColdChrome(counts: [nil, nil, 0, 0, 0], setResults: [false, false, true])
        let p = UIAccessPrewarmer(environment: env)
        p.requestOptIn(pid: 777, bundleID: "com.google.Chrome", bundleURL: URL(fileURLWithPath: "/Applications/X.app"))
        drain()
        XCTAssertEqual(env.sets, 3, "两次没窗口、两次没设上，第三次设上就停")
        XCTAssertEqual(env.touches, 5)
    }

    func testGivesUpAfterTheAttemptCap() {
        let env = ColdChrome(counts: Array(repeating: nil, count: 50), setResults: [])
        let p = UIAccessPrewarmer(environment: env)
        p.requestOptIn(pid: 778, bundleID: "com.google.Chrome", bundleURL: URL(fileURLWithPath: "/Applications/X.app"))
        drain()
        XCTAssertEqual(env.touches, UIAccessPrewarmer.attempts)
        XCTAssertEqual(env.sets, 0)
        // 放弃之后这个进程不算处理过：下次切过来再试
        p.requestOptIn(pid: 778, bundleID: "com.google.Chrome", bundleURL: URL(fileURLWithPath: "/Applications/X.app"))
        drain()
        XCTAssertEqual(env.touches, 2 * UIAccessPrewarmer.attempts)
    }

    func testOutcomeMessagesFitTheOverlayBudget() {
        let saved = L10n.shared.language
        defer { L10n.shared.language = saved }
        L10n.shared.language = .zh
        for m in UIAccessCopy.all + [UISnapshotFailureError(.frontmostIsSelf).message] {
            XCTAssertLessThanOrEqual(m.count, 24, m)
        }
        L10n.shared.language = .en
        for m in UIAccessCopy.all + [UISnapshotFailureError(.noAccessibility).message] {
            XCTAssertLessThanOrEqual(m.count, 50, m)
            XCTAssertFalse(m.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }, m)
        }
    }
}
