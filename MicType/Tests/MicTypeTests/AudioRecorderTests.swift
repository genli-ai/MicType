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
        /// 像真麦克风那样每 20 ms 交一块（320 个采样），直到 close 或 mute
        var streaming = false

        private let lock = NSLock()
        private var _opens = 0
        private var _running = false
        private var _closes = 0
        private var _format = MicFormat(sampleRate: 48000, channels: 1)
        private var deliver: ((UnsafeBufferPointer<Float>) -> Void)?
        private var _openedOnMain = false

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        var opens: Int { locked { _opens } }
        var isRunning: Bool { locked { _running } }
        var closes: Int { locked { _closes } }
        var openedOnMain: Bool { locked { _openedOnMain } }
        func setFormat(_ f: MicFormat) { locked { _format = f } }
        func currentFormat() -> MicFormat? { locked { _format } }

        private var muted = false
        /// 通知说一切正常、引擎也说在跑，就是再也不出声（2026-12-23 08:16 那种）
        func mute() { locked { muted = true } }

        func open(deliver: @escaping (UnsafeBufferPointer<Float>) -> Void,
                  dropped: @escaping () -> Void) throws -> MicFormat {
            let main = Thread.isMainThread
            locked { _opens += 1; _openedOnMain = _openedOnMain || main }
            gate?.wait()
            if let error = error { throw error }
            locked { _running = true; self.deliver = deliver }
            if autoAudio { emit(1600) }
            if streaming { pump() }
            return locked { _format }
        }

        func close() { locked { _running = false; _closes += 1 } }

        private func pump() {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { [weak self] in
                guard let self = self, self.isRunning, !self.locked({ self.muted }) else { return }
                self.emit(320, value: self.value)
                self.pump()
            }
        }
        var value: Float = 0.1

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

    /// 单测用的时限：判据不变，只是把秒缩成零点几秒
    private static func timing(ready: Double = 8, stall: Double = 1, attempt: Double = 5,
                               blocked: Double = 5) -> AudioRecorder.Timing {
        var timing = AudioRecorder.Timing()
        timing.ready = ready
        timing.blocked = blocked
        timing.tick = 0.02
        timing.recovery.stallAfter = stall
        timing.recovery.attemptTimeout = attempt
        return timing
    }

    private func recorder(_ rig: Rig, timing: AudioRecorder.Timing = AudioRecorderTests.timing()) -> AudioRecorder {
        AudioRecorder(makeCapture: rig.make, inputName: { "builtin" }, timing: timing)
    }

    private func mic(streaming: Bool = true) -> FakeCapture {
        let capture = FakeCapture()
        capture.streaming = streaming
        return capture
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
        XCTAssertEqual(recorder.stop().samples.count, 2400)
        XCTAssertTrue(waitUntil { !capture.isRunning })
        XCTAssertTrue(recorder.stop().samples.isEmpty)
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
        XCTAssertTrue(waitUntil { slow.opens == 1 })

        // 引擎还卡在启动里就停：立刻返回，一个采样都没有
        let stopping = Date()
        XCTAssertTrue(recorder.stop().samples.isEmpty)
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
        XCTAssertTrue(waitUntil { first.opens == 1 })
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
        XCTAssertEqual(recorder.stop().samples.count, 160)
    }

    /// 排在队列里还没轮到就作废了的启动：硬件一下都不碰
    func testCancelledWhileQueuedNeverOpensTheMicrophone() {
        let first = FakeCapture()
        first.gate = DispatchSemaphore(value: 0)
        let rig = Rig([first])
        let recorder = self.recorder(rig)
        _ = start(recorder)
        XCTAssertTrue(waitUntil { first.opens == 1 })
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
        let recorder = self.recorder(Rig([stuck]), timing: Self.timing(ready: 0.2, blocked: 0.15))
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
        XCTAssertEqual(recorder.stop().samples.count, 1600)
    }

    /// 用户没等到看门狗就松手了，那次启动照样可能把队列占死：到点一样要换队列
    func testAbandonedStuckStartStillFreesTheQueue() {
        let stuck = FakeCapture()
        stuck.gate = DispatchSemaphore(value: 0)
        let recorder = self.recorder(Rig([stuck]), timing: Self.timing(ready: 0.2, blocked: 0.15))
        _ = start(recorder)
        XCTAssertTrue(waitUntil { stuck.opens == 1 })
        _ = recorder.stop()
        settle(0.3)
        let next = start(recorder)
        XCTAssertTrue(waitUntil(1) { next.ready.count == 1 })
        _ = recorder.stop()
        stuck.gate?.signal()
        XCTAssertTrue(waitUntil { stuck.closes > 0 })
    }

    /// 上一轮卡死、这一轮已经排在它后面了：不必干等，也不必失败一次，自己换条队列起来
    func testQueuedStartMovesOffABlockedQueue() {
        let stuck = mic(streaming: false)
        stuck.gate = DispatchSemaphore(value: 0)
        let rig = Rig([stuck])
        let recorder = self.recorder(rig, timing: Self.timing(blocked: 0.2))
        _ = start(recorder)
        XCTAssertTrue(waitUntil { stuck.opens == 1 })
        _ = recorder.stop()
        let next = start(recorder)
        XCTAssertTrue(waitUntil(1) { next.ready.count == 1 })
        stuck.gate?.signal()
        XCTAssertTrue(waitUntil { stuck.closes > 0 && !stuck.isRunning })
        settle()
        // 旧队列醒过来之后，排在它后面的那一份启动已经过期，不许再开第三只引擎
        XCTAssertEqual(rig.made.count, 2)
        _ = recorder.stop()
    }

    // MARK: - 断流

    /// 2026-12-23 08:16：配置变更被判成无害而忽略，引擎报告在跑，却再也没有一块音频
    func testStallAfterAnIgnoredNotificationReopensOnAFreshEngine() {
        let first = mic(), second = mic()
        second.value = 0.2
        let rig = Rig([first, second])
        let recorder = self.recorder(rig, timing: Self.timing(stall: 0.15))
        let outcome = start(recorder)
        var errors = 0
        recorder.onError = { _ in errors += 1 }
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 })
        settle()
        first.mute()
        first.onConfigurationChange?()
        XCTAssertTrue(first.isRunning, "它自己还说在跑")
        XCTAssertTrue(waitUntil { second.isRunning })
        settle()
        XCTAssertEqual(rig.made.count, 2, "一次断流只重开一次")
        XCTAssertGreaterThan(first.closes, 0)
        let samples = recorder.stop().samples
        XCTAssertEqual(samples.first, 0.1)
        XCTAssertEqual(samples.last, 0.2)
        XCTAssertEqual(outcome.ready.count, 1, "重开不该再报一次就绪")
        XCTAssertEqual(errors, 0)
    }

    /// 重开之后还是没声：两次就收手，报一次错，已经录到的一个采样都不少
    func testTwoSilentReopensGiveUpOnce() {
        let first = mic(streaming: false)
        let silent = (0..<3).map { _ -> FakeCapture in
            let capture = mic(streaming: false)
            capture.autoAudio = false
            return capture
        }
        let rig = Rig([first] + silent)
        let recorder = self.recorder(rig, timing: Self.timing(stall: 0.1, attempt: 0.15))
        var errors: [String] = []
        recorder.onError = { errors.append($0.message) }
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { !errors.isEmpty })
        settle(0.4)
        XCTAssertEqual(errors, [UserMessage.audioDeviceChanged])
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertEqual(rig.made.count, 3, "首次 + 两次重开")
        XCTAssertTrue(recorder.isRecording)
        let take = recorder.stop()
        XCTAssertEqual(take.samples.count, 1600)
        XCTAssertGreaterThan(take.wallSeconds, take.recordedSeconds)
        XCTAssertTrue(waitUntil { rig.made.allSatisfy { !$0.isRunning } })
    }

    /// 重开当场报错（没有设备）同样是两次
    func testTwoFailedReopensGiveUpOnce() {
        let first = mic(streaming: false), bad = FakeCapture(), worse = FakeCapture()
        bad.error = MTError(UserMessage.noMicrophone)
        worse.error = MTError(UserMessage.noMicrophone)
        let rig = Rig([first, bad, worse])
        let recorder = self.recorder(rig, timing: Self.timing(stall: 0.1))
        var errors = 0
        recorder.onError = { _ in errors += 1 }
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { errors > 0 })
        settle(0.3)
        XCTAssertEqual(errors, 1)
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertEqual(rig.made.count, 3)
        XCTAssertEqual(recorder.stop().samples.count, 1600)
    }

    /// 重开卡死：第二次重开不排在它后面；stop 立刻返回；下一次录音照常；醒过来的那只自己关掉
    func testStuckReopenNeitherBlocksStopNorTheNextTake() {
        let first = mic(streaming: false), stuck = mic()
        stuck.gate = DispatchSemaphore(value: 0)
        let rig = Rig([first, stuck])
        let recorder = self.recorder(rig, timing: Self.timing(stall: 0.1, blocked: 0.2))
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 && stuck.opens == 1 })
        let stopping = Date()
        XCTAssertEqual(recorder.stop().samples.count, 1600)
        XCTAssertLessThan(Date().timeIntervalSince(stopping), 0.05)

        let next = start(recorder)
        XCTAssertTrue(waitUntil(1) { next.ready.count == 1 })
        stuck.gate?.signal()
        XCTAssertTrue(waitUntil { stuck.closes > 0 && !stuck.isRunning })
        _ = recorder.stop()
        XCTAssertTrue(waitUntil { rig.made.allSatisfy { !$0.isRunning } })
    }

    func testStuckReopenIsRetriedOnAFreshQueue() {
        let first = mic(streaming: false), stuck = mic(), third = mic()
        stuck.gate = DispatchSemaphore(value: 0)
        stuck.value = 0.9
        third.value = 0.3
        let rig = Rig([first, stuck, third])
        let recorder = self.recorder(rig, timing: Self.timing(stall: 0.1, attempt: 0.2))
        _ = start(recorder)
        XCTAssertTrue(waitUntil { third.isRunning })
        // 卡死的那只醒过来开始出声：过期了，它的声音一块都不许混进来
        stuck.gate?.signal()
        XCTAssertTrue(waitUntil { stuck.closes > 0 })
        settle()
        let samples = recorder.stop().samples
        XCTAssertFalse(samples.contains(0.9))
        XCTAssertEqual(samples.last, 0.3)
    }

    func testNothingReopensAfterStop() {
        let capture = mic(streaming: false)
        let rig = Rig([capture])
        let recorder = self.recorder(rig, timing: Self.timing(stall: 0.1))
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 })
        _ = recorder.stop()
        settle(0.4)
        XCTAssertEqual(rig.made.count, 1)
        XCTAssertTrue(waitUntil { !capture.isRunning })
    }

    /// 全零的块不是断流：耳机降噪可能合法地送零，为它反复重开会真的丢字
    func testAllZeroBlocksDoNotReopen() {
        let capture = mic()
        capture.value = 0
        let rig = Rig([capture])
        let recorder = self.recorder(rig, timing: Self.timing(stall: 0.15))
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 })
        settle(0.5)
        XCTAssertEqual(rig.made.count, 1)
        _ = recorder.stop()
    }

    /// 蓝牙要三秒才出声：就绪之前没有"断流"这回事，归启动看门狗管
    func testSlowStartIsNotAStall() {
        let slow = mic()
        slow.gate = DispatchSemaphore(value: 0)
        let rig = Rig([slow])
        let recorder = self.recorder(rig, timing: Self.timing(stall: 0.1, attempt: 0.1, blocked: 0.1))
        let outcome = start(recorder)
        settle(0.5)
        XCTAssertEqual(rig.made.count, 1)
        slow.gate?.signal()
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 })
        settle()
        XCTAssertEqual(rig.made.count, 1)
        XCTAssertTrue(outcome.failures.isEmpty)
        _ = recorder.stop()
    }

    // MARK: - 录音途中换设备

    func testConfigurationChangeKeepsTheAudioAlreadyRecorded() {
        let first = mic(streaming: false), second = mic(streaming: false)
        let rig = Rig([first, second])
        let recorder = self.recorder(rig)
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 && first.isRunning })
        settle(0.05)

        // 无害通知：格式没变、还在跑 → 不打断
        first.onConfigurationChange?()
        settle()
        XCTAssertEqual(rig.made.count, 1)

        first.setFormat(MicFormat(sampleRate: 16000, channels: 1))
        first.onConfigurationChange?()
        XCTAssertTrue(waitUntil { second.isRunning })
        settle()
        XCTAssertEqual(outcome.ready.count, 1)
        XCTAssertFalse(first.isRunning)
        XCTAssertEqual(recorder.stop().samples.count, 3200)
    }

    /// 每开一只就又变一次：到上限（6 次）收手，不会没完没了
    func testEndlessConfigurationChangesStopAtTheLimit() {
        let rig = Rig([])
        let recorder = self.recorder(rig)
        var errors = 0
        recorder.onError = { _ in errors += 1 }
        let outcome = start(recorder)
        XCTAssertTrue(waitUntil { outcome.ready.count == 1 })
        for _ in 0..<20 where errors == 0 {
            let count = rig.made.count
            guard let last = rig.made.last, waitUntil(3, { last.isRunning }) else { break }
            settle(0.03)
            last.setFormat(MicFormat(sampleRate: 16000, channels: 1))
            last.onConfigurationChange?()
            waitUntil(1) { rig.made.count > count || errors > 0 }
        }
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(rig.made.count, 7, "首次 + 6 次重开")
        XCTAssertEqual(recorder.stop().samples.count, 7 * 1600)
    }
}
