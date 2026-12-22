import CoreAudio
import XCTest
@testable import MicType

/// 录音器的后台启动：用假引擎真跑那些只有真机（蓝牙耳机）上才有的时序。
/// 一下真麦克风都不碰。
final class AudioRecorderTests: XCTestCase {

    // MARK: - 假引擎

    final class FakeCapture: MicCapture, @unchecked Sendable {
        var onConfigurationChange: (() -> Void)?
        /// 非 nil 时 open 卡在它上面，直到用例 signal
        var gate: DispatchSemaphore?
        var error: Error?
        /// open 返回之后自己先交一块音频
        var autoAudio = true

        private let lock = NSLock()
        private var _opens: [AudioDeviceID?] = []
        private var _running = false
        private var _closes = 0
        private var _format = MicFormat(sampleRate: 48000, channels: 1)
        private var deliver: ((UnsafeBufferPointer<Float>) -> Void)?
        private var _openedOnMain = false

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        var opens: [AudioDeviceID?] { locked { _opens } }
        var isRunning: Bool { locked { _running } }
        var closes: Int { locked { _closes } }
        var openedOnMain: Bool { locked { _openedOnMain } }
        func setFormat(_ f: MicFormat) { locked { _format = f } }
        func currentFormat() -> MicFormat? { locked { _format } }

        func open(redirectTo device: AudioDeviceID?,
                  deliver: @escaping (UnsafeBufferPointer<Float>) -> Void) throws -> MicFormat {
            let main = Thread.isMainThread
            locked { _opens.append(device); _openedOnMain = _openedOnMain || main }
            gate?.wait()
            if let error = error { throw error }
            locked { _running = true; self.deliver = deliver }
            if autoAudio { emit(1600) }
            return locked { _format }
        }

        func close() { locked { _running = false; _closes += 1 } }

        /// 交一块音频（close 之后也能交：真机上 removeTap 不保证回调已经返回）
        func emit(_ count: Int, value: Float = 0.1) {
            guard let deliver = locked({ self.deliver }) else { return }
            [Float](repeating: value, count: count).withUnsafeBufferPointer { deliver($0) }
        }
    }

    /// 每次要引擎就按顺序发一只，发完了就现造
    private final class Rig: @unchecked Sendable {
        private let lock = NSLock()
        private var prepared: [FakeCapture]
        private var _made: [FakeCapture] = []
        var made: [FakeCapture] { lock.lock(); defer { lock.unlock() }; return _made }
        init(_ prepared: [FakeCapture]) { self.prepared = prepared }
        func make() -> MicCapture {
            lock.lock(); defer { lock.unlock() }
            let next = prepared.isEmpty ? FakeCapture() : prepared.removeFirst()
            _made.append(next)
            return next
        }
    }

    private static let plain = MicRoute(redirectTo: nil, inputName: "builtin", defaultName: "builtin")
    private static let rerouted = MicRoute(redirectTo: 42, inputName: "builtin", defaultName: "bluetooth")

    /// 一次 start 之后发生的事
    private final class Outcome {
        var ready: [MicReady] = []
        var failures: [MTError] = []
    }

    private func start(_ recorder: AudioRecorder) -> Outcome {
        let outcome = Outcome()
        recorder.start(onReady: { XCTAssertTrue(Thread.isMainThread); outcome.ready.append($0) },
                       onFailure: { XCTAssertTrue(Thread.isMainThread); outcome.failures.append($0) })
        return outcome
    }

    @discardableResult
    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    private func settle(_ seconds: TimeInterval = 0.1) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func recorder(_ rig: Rig, route: MicRoute = AudioRecorderTests.plain,
                          timeout: TimeInterval = 8) -> AudioRecorder {
        AudioRecorder(makeCapture: rig.make, makeRoute: { route }, readyTimeout: timeout)
    }

    // MARK: - 正常一轮

    func testReadyMeansFirstAudioNotEngineStart() {
        let capture = FakeCapture()
        capture.autoAudio = false
        let recorder = self.recorder(Rig([capture]))
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { capture.isRunning })
        settle()
        XCTAssertTrue(outcome.ready.isEmpty, "引擎起来了但还没出声，不算就绪")
        capture.emit(1600)
        XCTAssertTrue(waitUntil { !outcome.ready.isEmpty })
        XCTAssertEqual(outcome.ready[0].leadIn, 0.1, accuracy: 0.0001)
        capture.emit(800)
        settle()
        XCTAssertEqual(outcome.ready.count, 1)
        XCTAssertFalse(capture.openedOnMain)
        XCTAssertEqual(recorder.snapshot(fromSampleIndex: 1600, maxCount: 100).count, 100)
        XCTAssertEqual(recorder.stop().count, 2400)
        XCTAssertTrue(waitUntil { !capture.isRunning })
        XCTAssertTrue(recorder.stop().isEmpty)
    }

    // MARK: - 慢启动

    func testSlowStartNeverBlocksTheMainThread() {
        let slow = FakeCapture()
        slow.gate = DispatchSemaphore(value: 0)
        let recorder = self.recorder(Rig([slow]))
        let began = Date()
        let outcome = start(recorder)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.05)
        XCTAssertTrue(waitUntil { slow.opens.count == 1 })

        // 引擎还卡在启动里就停：立刻返回，一个采样都没有
        let stopping = Date()
        XCTAssertTrue(recorder.stop().isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(stopping), 0.05)
        XCTAssertFalse(recorder.isRecording)

        // 三秒后启动终于返回：必须立刻关掉麦克风，而且谁都不许收到就绪
        slow.gate?.signal()
        XCTAssertTrue(waitUntil { slow.closes >= 1 && !slow.isRunning })
        settle()
        XCTAssertTrue(outcome.ready.isEmpty)
        XCTAssertTrue(outcome.failures.isEmpty)
    }

    /// 上一轮的迟到回调（音频、就绪、失败）不许串进下一轮
    func testLateCallbacksDoNotLeakIntoTheNextTake() {
        let first = FakeCapture(), second = FakeCapture()
        first.gate = DispatchSemaphore(value: 0)
        second.autoAudio = false
        let recorder = self.recorder(Rig([first, second]))
        var levels: [Float] = []
        recorder.onLevel = { levels.append($0) }
        let one = start(recorder)
        XCTAssertTrue(waitUntil { first.opens.count == 1 })
        _ = recorder.stop()
        let two = start(recorder)
        first.gate?.signal()
        XCTAssertTrue(waitUntil { second.isRunning })
        first.emit(4000, value: 0.9)
        settle()
        XCTAssertTrue(one.ready.isEmpty)
        XCTAssertTrue(two.ready.isEmpty, "第一轮的音频不能把第二轮弄成就绪")
        XCTAssertTrue(levels.isEmpty)
        XCTAssertFalse(first.isRunning)
        second.emit(160)
        XCTAssertTrue(waitUntil { two.ready.count == 1 })
        XCTAssertEqual(recorder.stop().count, 160)
    }

    /// 排在队列里还没轮到就作废了的启动：硬件一下都不碰
    func testCancelledWhileQueuedNeverOpensTheMicrophone() {
        let first = FakeCapture()
        first.gate = DispatchSemaphore(value: 0)
        let rig = Rig([first])
        let recorder = self.recorder(rig)
        _ = start(recorder)
        XCTAssertTrue(waitUntil { first.opens.count == 1 })
        _ = recorder.stop()
        _ = start(recorder)
        _ = recorder.stop()
        first.gate?.signal()
        XCTAssertTrue(waitUntil { !first.isRunning && first.closes > 0 })
        settle()
        XCTAssertEqual(rig.made.count, 1)
    }

    // MARK: - 失败与看门狗

    func testStartFailureIsReportedOnceAndReleasesTheRecorder() {
        let broken = FakeCapture()
        broken.error = MTError(UserMessage.noMicrophone)
        let recorder = self.recorder(Rig([broken]))
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { !outcome.failures.isEmpty })
        settle()
        XCTAssertEqual(outcome.failures.map(\.message), [UserMessage.noMicrophone])
        XCTAssertFalse(recorder.isRecording)
        // 下一轮照常
        let next = start(recorder)
        XCTAssertTrue(waitUntil { next.ready.count == 1 })
        _ = recorder.stop()
    }

    func testWatchdogFailsAStuckStartAndFreesTheNextOne() {
        let stuck = FakeCapture()
        stuck.gate = DispatchSemaphore(value: 0)
        let recorder = self.recorder(Rig([stuck]), timeout: 0.2)
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { !outcome.failures.isEmpty })
        XCTAssertEqual(outcome.failures.map(\.message), [UserMessage.recordingStartFailed])
        XCTAssertFalse(recorder.isRecording)

        // 旧队列还卡着，新一轮照样起得来
        let next = start(recorder)
        XCTAssertTrue(waitUntil { next.ready.count == 1 })
        XCTAssertFalse(stuck.isRunning)

        // 卡死的那次后来又活过来：自己关掉，不影响正在录的这一轮
        stuck.gate?.signal()
        XCTAssertTrue(waitUntil { stuck.closes > 0 && !stuck.isRunning })
        settle(0.3)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertTrue(next.failures.isEmpty, "就绪之后看门狗不该再响")
        XCTAssertEqual(recorder.stop().count, 1600)
    }

    /// 用户没等到看门狗就松手了，那次启动照样可能把队列占死：到点一样要换队列
    func testAbandonedStuckStartStillFreesTheQueue() {
        let stuck = FakeCapture()
        stuck.gate = DispatchSemaphore(value: 0)
        let recorder = self.recorder(Rig([stuck]), timeout: 0.2)
        _ = start(recorder)
        XCTAssertTrue(waitUntil { stuck.opens.count == 1 })
        _ = recorder.stop()
        settle(0.3)
        let next = start(recorder)
        XCTAssertTrue(waitUntil(1) { next.ready.count == 1 })
        _ = recorder.stop()
        stuck.gate?.signal()
        XCTAssertTrue(waitUntil { stuck.closes > 0 })
    }

    // MARK: - 改用内建麦克风

    func testFailedRerouteFallsBackToTheDefaultOnAFreshEngine() {
        for error in [MicRerouteRejected(reason: "format mismatch"),
                      MTError(UserMessage.recordingStartFailed)] as [Error] {
            let redirected = FakeCapture()
            redirected.error = error
            let rig = Rig([redirected])
            let recorder = self.recorder(rig, route: Self.rerouted)
            let outcome = start(recorder)
            XCTAssertTrue(waitUntil { outcome.ready.count == 1 })
            XCTAssertTrue(outcome.failures.isEmpty)
            XCTAssertEqual(rig.made.count, 2)
            XCTAssertEqual(rig.made[0].opens, [42])
            XCTAssertGreaterThan(rig.made[0].closes, 0)
            XCTAssertEqual(rig.made[1].opens, [nil])

            // 之后蓝牙换格式：不再重试改道，原引擎重开
            rig.made[1].setFormat(MicFormat(sampleRate: 16000, channels: 1))
            rig.made[1].onConfigurationChange?()
            XCTAssertTrue(waitUntil { rig.made[1].opens.count == 2 })
            XCTAssertEqual(rig.made[1].opens, [nil, nil])
            XCTAssertEqual(rig.made.count, 2)
            _ = recorder.stop()
        }
    }

    /// 改道之后一声不出 → 这一轮报失败，本次运行里不再改道
    func testSilentRerouteIsNotRepeated() {
        let mute = FakeCapture()
        mute.autoAudio = false
        let rig = Rig([mute])
        let recorder = self.recorder(rig, route: Self.rerouted, timeout: 0.2)
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { !outcome.failures.isEmpty })
        let next = start(recorder)
        XCTAssertTrue(waitUntil { next.ready.count == 1 })
        XCTAssertEqual(rig.made[1].opens, [nil])
        _ = recorder.stop()
    }

    /// 改道招来的配置变更：同一只引擎原样重开一次；还没出声又变 → 全新引擎走系统默认
    func testUnstableRerouteGivesUpAfterOneRetry() {
        let shaky = FakeCapture()
        shaky.autoAudio = false
        let rig = Rig([shaky])
        let recorder = self.recorder(rig, route: Self.rerouted)
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { shaky.isRunning })
        shaky.setFormat(MicFormat(sampleRate: 44100, channels: 1))
        shaky.onConfigurationChange?()
        XCTAssertTrue(waitUntil { shaky.opens.count == 2 })
        XCTAssertEqual(shaky.opens, [42, 42])
        settle(0.05)
        shaky.setFormat(MicFormat(sampleRate: 48000, channels: 1))
        shaky.onConfigurationChange?()
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 })
        XCTAssertEqual(rig.made.count, 2)
        XCTAssertEqual(rig.made[1].opens, [nil])
        _ = recorder.stop()
    }

    // MARK: - 录音途中换设备

    func testConfigurationChangeKeepsTheAudioAlreadyRecorded() {
        let capture = FakeCapture()
        let recorder = self.recorder(Rig([capture]))
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 })

        // 无害通知：格式没变、还在跑 → 不打断
        capture.onConfigurationChange?()
        settle()
        XCTAssertEqual(capture.opens.count, 1)

        capture.setFormat(MicFormat(sampleRate: 16000, channels: 1))
        capture.onConfigurationChange?()
        XCTAssertTrue(waitUntil { capture.opens.count == 2 && capture.isRunning })
        settle()
        XCTAssertEqual(outcome.ready.count, 1, "重开不该再报一次就绪")
        XCTAssertEqual(recorder.stop().count, 3200)
    }

    /// 重开也失败了：报 onError，已经录到的那半句还拿得到
    func testBrokenReinstallStillHandsOverTheTake() {
        let capture = FakeCapture()
        let recorder = self.recorder(Rig([capture]))
        var errors: [String] = []
        recorder.onError = { errors.append($0.message) }
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 })
        capture.error = MTError(UserMessage.recordingStartFailed)
        capture.setFormat(MicFormat(sampleRate: 0, channels: 0))
        capture.onConfigurationChange?()
        XCTAssertTrue(waitUntil { !errors.isEmpty })
        XCTAssertEqual(errors, [UserMessage.audioDeviceChanged])
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(recorder.stop().count, 1600)
    }
}
