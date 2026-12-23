import XCTest
@testable import MicType

/// 断流的判据与次数、录音体检的数字、两条附注的阈值——全是纯函数。
final class MicRecoveryTests: XCTestCase {

    // MARK: 断流

    func testBlocksArrivingMeansNothingToDo() {
        var recovery = MicRecovery()
        for i in 0..<100 {
            let now = Double(i) * 0.25
            // 蓝牙 16 kHz 上一块就是 0.256 秒
            XCTAssertEqual(recovery.check(now: now, lastBlockAt: now - 0.26), .none)
        }
        XCTAssertEqual(recovery.check(now: 100, lastBlockAt: 99.01), .none)
        XCTAssertEqual(recovery.reopens, 0)
    }

    func testStallReopensOnceAndWaits() {
        var recovery = MicRecovery()
        XCTAssertEqual(recovery.check(now: 11, lastBlockAt: 10), .reopen)
        // 蓝牙重开要三秒多：这期间不许重复触发
        for now in stride(from: 11.25, to: 16.0, by: 0.25) {
            XCTAssertEqual(recovery.check(now: now, lastBlockAt: 10), .none)
        }
        XCTAssertEqual(recovery.reopens, 1)
        // 出声了
        XCTAssertEqual(recovery.check(now: 15.9, lastBlockAt: 15.8), .none)
        XCTAssertNil(recovery.attemptStartedAt)
    }

    func testTwoTimeoutsInARowGiveUp() {
        var recovery = MicRecovery()
        XCTAssertEqual(recovery.check(now: 11, lastBlockAt: 10), .reopen)
        XCTAssertEqual(recovery.check(now: 16, lastBlockAt: 10), .reopen)
        XCTAssertEqual(recovery.failures, 1)
        XCTAssertEqual(recovery.check(now: 20.9, lastBlockAt: 10), .none)
        XCTAssertEqual(recovery.check(now: 21, lastBlockAt: 10), .giveUp)
        XCTAssertEqual(recovery.reopens, 2)
    }

    func testANewBlockClearsTheFailureCount() {
        var recovery = MicRecovery()
        _ = recovery.check(now: 11, lastBlockAt: 10)
        _ = recovery.check(now: 16, lastBlockAt: 10)
        XCTAssertEqual(recovery.failures, 1)
        XCTAssertEqual(recovery.check(now: 17, lastBlockAt: 16.9), .none)
        XCTAssertEqual(recovery.failures, 0)
    }

    /// 当场报错不立刻再试：等下一拍的断流判据
    func testOpenFailureWaitsForTheNextTick() {
        var recovery = MicRecovery()
        XCTAssertEqual(recovery.openFailed(), .none, "没有在重开时的报错不归它管")
        _ = recovery.check(now: 11, lastBlockAt: 10)
        XCTAssertEqual(recovery.openFailed(), .none)
        XCTAssertEqual(recovery.check(now: 11.25, lastBlockAt: 10), .reopen)
        XCTAssertEqual(recovery.openFailed(), .giveUp)
    }

    /// 断流与配置变更共用一个计数：哪怕每次重开都能出一声，6 次之后也收手
    func testReopensAreCappedAcrossBothReasons() {
        var recovery = MicRecovery()
        var now = 0.0
        for i in 0..<6 {
            now += 10
            let action = i % 2 == 0 ? recovery.check(now: now, lastBlockAt: now - 2)
                                    : recovery.configurationChanged(now: now)
            XCTAssertEqual(action, .reopen)
            XCTAssertEqual(recovery.check(now: now + 1, lastBlockAt: now + 0.9), .none)
        }
        XCTAssertEqual(recovery.failures, 0)
        XCTAssertEqual(recovery.configurationChanged(now: 100), .giveUp)
        XCTAssertEqual(recovery.check(now: 100, lastBlockAt: 90), .giveUp)
    }

    // MARK: 体检

    func testLevelsPerTenSeconds() {
        let samples = [Float](repeating: 0.1, count: 160_000) + [Float](repeating: 0, count: 160_000)
            + [Float](repeating: 1, count: 16_000)
        let levels = MicHealth.levels(samples)
        XCTAssertEqual(levels.cells, ["-20", "-inf", "0"])
        XCTAssertEqual(levels.zeroPercent, 48)
        XCTAssertEqual(MicHealth.levels([]), MicHealth.Levels(zeroPercent: 0, cells: []))
    }

    func testLevelsNeverExceedSixtyCells() {
        let levels = MicHealth.levels([Float](repeating: 0.1, count: 16_000 * 604))
        XCTAssertEqual(levels.cells.count, 60)
    }

    /// 坏数据（2026-12-23 见过 peak=14.9）不许把日志这一步弄崩
    func testBrokenSamplesDoNotCrash() {
        XCTAssertEqual(MicHealth.levels([.nan, 0.1]).cells, ["nan"])
        XCTAssertEqual(MicHealth.levels([.infinity]).cells, ["nan"])
        XCTAssertEqual(MicHealth.levels([10, 10]).cells, ["20"])
    }

    // MARK: 两条附注

    func testMissingAudioThreshold() {
        // 08:16 那一段：墙钟 26 秒，只录到 1.36 秒
        XCTAssertTrue(MicHealth.missingAudio(wallSeconds: 26, recordedSeconds: 1.36))
        XCTAssertFalse(MicHealth.missingAudio(wallSeconds: 5, recordedSeconds: 3.2), "2 秒以内不说")
        XCTAssertTrue(MicHealth.missingAudio(wallSeconds: 5, recordedSeconds: 2.9))
        XCTAssertFalse(MicHealth.missingAudio(wallSeconds: 100, recordedSeconds: 91), "一成以内不说")
        XCTAssertTrue(MicHealth.missingAudio(wallSeconds: 100, recordedSeconds: 89))
        XCTAssertFalse(MicHealth.missingAudio(wallSeconds: 0, recordedSeconds: 3))
    }

    func testBarelyRecognizedMatchesTheEvidence() {
        XCTAssertTrue(MicHealth.barelyRecognized(seconds: 229.89, characters: 4))
        XCTAssertTrue(MicHealth.barelyRecognized(seconds: 148.99, characters: 15))
        XCTAssertTrue(MicHealth.barelyRecognized(seconds: 30, characters: 0))
        XCTAssertFalse(MicHealth.barelyRecognized(seconds: 148.89, characters: 800))
        XCTAssertFalse(MicHealth.barelyRecognized(seconds: 29.9, characters: 0), "短句说得少很正常")
        XCTAssertFalse(MicHealth.barelyRecognized(seconds: 40, characters: 12))
    }
}
