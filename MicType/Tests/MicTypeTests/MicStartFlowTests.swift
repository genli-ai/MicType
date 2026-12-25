import AVFoundation
import CoreAudio
import XCTest
@testable import MicType

/// 装 tap 的格式、开始音 / 准备提示的时机、松手去向——三块纯函数。
final class MicStartFlowTests: XCTestCase {

    // MARK: 传输类型（只进日志）

    func testTransportNames() {
        XCTAssertEqual(MicTransport.name(nil), "unknown")
        XCTAssertEqual(MicTransport.name(kAudioDeviceTransportTypeBluetooth), "bluetooth")
        XCTAssertEqual(MicTransport.name(kAudioDeviceTransportTypeBuiltIn), "builtin")
        XCTAssertFalse(MicTransport.currentDefault().isEmpty)
    }

    // MARK: 装 tap 的采样率（错一次就是 NSException 崩溃）

    func testTapRateFollowsTheHardware() {
        // 换设备之后 outputFormat 还停在蓝牙的 16k
        let hardware = MicFormat(sampleRate: 48000, channels: 1)
        let stale = MicFormat(sampleRate: 16000, channels: 1)
        XCTAssertEqual(MicTapFormat.systemDefault(hardware: hardware, output: stale), hardware)
    }

    /// 没有麦克风的 Mac mini 实测：硬件 0 Hz / 0 ch，outputFormat 却报 44100 / 2——拿后者装 tap 当场崩
    func testNoMicrophoneIsNotMistakenForAUsableFormat() {
        XCTAssertNil(MicTapFormat.systemDefault(hardware: MicFormat(sampleRate: 0, channels: 0),
                                                output: MicFormat(sampleRate: 44100, channels: 2)))
    }

    /// 真引擎在没有任何输入设备的机器上：必须是一句"没有麦克风"，不是崩溃。
    /// 有输入设备的机器跳过——那会真的打开麦克风
    func testRealCaptureWithoutAnyInputDeviceFailsCleanly() throws {
        try XCTSkipIf(InputDevices.defaultDeviceID != nil, "这台机器有麦克风，不在单测里打开它")
        let capture = AVMicCapture()
        XCTAssertThrowsError(try capture.open(deliver: { _ in }, dropped: {})) { error in
            XCTAssertEqual((error as? MTError)?.message, UserMessage.noMicrophone)
        }
        capture.close()
        XCTAssertFalse(capture.isRunning)
    }

    // MARK: 任意声道数（聚合设备 / 虚拟声卡）

    private let rates: [Double] = [16000, 24000, 44100, 48000]

    /// 每块 4096 帧喂几块，返回 16 kHz 输出和丢掉的块数。signal(声道, 第几帧) 给出采样
    private func run(channels: UInt32, rate: Double = 48000, blocks: Int = 6,
                     signal: (Int, Int) -> Float) throws -> (samples: [Float], dropped: Int) {
        let format = try XCTUnwrap(MicTapFormat.make(MicFormat(sampleRate: rate, channels: channels)))
        let converter = try XCTUnwrap(MicConverter(sampleRate: rate))
        var samples: [Float] = []
        var dropped = 0
        for block in 0..<blocks {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
            buffer.frameLength = 4096
            let data = try XCTUnwrap(buffer.floatChannelData)
            for c in 0..<Int(channels) {
                for i in 0..<4096 { data[c][i * buffer.stride] = signal(c, block * 4096 + i) }
            }
            converter.convert(buffer, deliver: { samples += $0 }, dropped: { dropped += 1 })
        }
        return (samples, dropped)
    }

    private func tone(_ frame: Int, rate: Double = 48000) -> Float {
        0.5 * Float(sin(2 * Double.pi * 440 * Double(frame) / rate))
    }

    /// 掐掉开头：重采样滤波器刚起步那几毫秒不算
    private func peak(_ samples: [Float]) -> Float { samples.dropFirst(400).map(abs).max() ?? 0 }

    /// 5.5.1 / 5.5.2：3 声道的格式建不出来，录音每次都起不来
    func testAnyChannelCountCanBeRecorded() throws {
        for channels: UInt32 in [1, 2, 3, 4, 9] {
            for rate in rates {
                let format = MicTapFormat.make(MicFormat(sampleRate: rate, channels: channels))
                XCTAssertEqual(format?.channelCount, channels, "ch=\(channels) rate=\(rate)")
                XCTAssertEqual(format?.sampleRate, rate)
                guard format != nil else { continue }
                let last = Int(channels) - 1
                let result = try run(channels: channels, rate: rate) { c, i in c == last ? tone(i, rate: rate) : 0 }
                XCTAssertEqual(peak(result.samples), 0.5, accuracy: 0.02, "ch=\(channels) rate=\(rate)")
                XCTAssertEqual(result.dropped, 0)
            }
        }
    }

    /// 系统自己报的格式采样率对得上就原样用；停在旧设备上的不许用（采样率错 = 崩溃）
    func testSystemFormatIsReusedOnlyWhenItMatchesTheHardware() throws {
        let wanted = MicFormat(sampleRate: 48000, channels: 3)
        let same = try XCTUnwrap(MicTapFormat.make(wanted))
        XCTAssertTrue(MicTapFormat.make(wanted, output: same) === same)
        let stale = try XCTUnwrap(MicTapFormat.make(MicFormat(sampleRate: 16000, channels: 3)))
        XCTAssertEqual(MicTapFormat.make(wanted, output: stale)?.sampleRate, 48000)
    }

    /// 真麦克风可能在任何一个声道，其余是纯零：不许录成静音，也不许掉 9.5 dB
    func testVoiceOnAnySingleChannelKeepsItsLevel() throws {
        for channels: UInt32 in [2, 3] {
            for live in 0..<Int(channels) {
                let result = try run(channels: channels) { c, i in c == live ? tone(i) : 0 }
                XCTAssertEqual(peak(result.samples), 0.5, accuracy: 0.02, "ch=\(channels) live=\(live)")
                XCTAssertEqual(result.dropped, 0)
            }
        }
    }

    func testIdenticalChannelsDoNotClip() throws {
        let result = try run(channels: 3) { _, i in tone(i) }
        XCTAssertEqual(peak(result.samples), 0.5, accuracy: 0.02)
    }

    /// 全零照常交付：算进 dropped 的话，断流检查会误以为麦克风没出声
    func testSilenceIsStillDelivered() throws {
        let result = try run(channels: 3) { _, _ in 0 }
        XCTAssertGreaterThan(result.samples.count, 7000)
        XCTAssertTrue(result.samples.allSatisfy { $0 == 0 })
        XCTAssertEqual(result.dropped, 0)
    }

    /// 录到一半另一个声道才出声：接着录，除数只增不减。顺带用交错排列和变化的声道数各走一遍
    func testDownmixDivisorOnlyGrows() {
        var downmix = MicDownmix()
        func mix(_ frames: [[Float]], channels: Int) -> [Float] {
            var interleaved = frames.flatMap { $0 }
            var out = [Float](repeating: 9, count: frames.count)
            interleaved.withUnsafeMutableBufferPointer { all in
                let pointers = (0..<channels).map { all.baseAddress! + $0 }
                downmix.mix(pointers, count: channels, frames: frames.count, stride: channels, into: &out)
            }
            return out
        }
        XCTAssertEqual(mix([[0, 0, 0], [0, 0, 0]], channels: 3), [0, 0])
        XCTAssertEqual(downmix.heardCount, 0)
        XCTAssertEqual(mix([[0, 0.5, 0], [0, -0.5, 0]], channels: 3), [0.5, -0.5])
        XCTAssertEqual(downmix.heardCount, 1)
        XCTAssertEqual(mix([[0, 0.5, 0], [0, 0.5, 0.25]], channels: 3), [0.25, 0.375])
        XCTAssertEqual(downmix.heardCount, 2)
        XCTAssertEqual(mix([[0, 0.5, 0]], channels: 3), [0.25], "静下来的声道仍然算数，音量不跳回去")
        XCTAssertEqual(mix([[0, 0.5]], channels: 2), [0.25], "声道变少也不越界")
        XCTAssertEqual(downmix.heardCount, 2)
    }

    // MARK: 开始音 / 准备提示

    /// 快设备：先就绪，手势后确认 → 确认那一刻同时响、同时现身，没有「准备中」
    func testReadyThenConfirmed() {
        var flow = MicStartFlow()
        XCTAssertEqual(flow.micReady(), [])
        XCTAssertEqual(flow.gestureConfirmed(), [.startCue, .reveal])
        XCTAssertFalse(flow.preparingDue())
        XCTAssertEqual(flow.stopRoute, .transcribe)
    }

    /// 蓝牙：手势先确认 → 马上现身但不响；就绪了才响
    func testConfirmedThenReady() {
        var flow = MicStartFlow()
        XCTAssertEqual(flow.gestureConfirmed(), [.reveal, .schedulePreparing])
        XCTAssertEqual(flow.stopRoute, .tellNotReady)
        XCTAssertTrue(flow.preparingDue())
        XCTAssertEqual(flow.micReady(), [.hidePreparing, .startCue])
        XCTAssertTrue(flow.preparingShown)
        XCTAssertEqual(flow.stopRoute, .transcribe)
    }

    /// 0.25 s 内就绪：到点那一眼必须看到"已经好了"，不许闪一下
    func testPreparingNeverFlashesOnAFastDevice() {
        var flow = MicStartFlow()
        _ = flow.gestureConfirmed()
        _ = flow.micReady()
        XCTAssertFalse(flow.preparingDue())
        XCTAssertFalse(flow.preparingShown)
    }

    func testCuePlaysExactlyOncePerTake() {
        for readyFirst in [true, false] {
            var flow = MicStartFlow()
            var steps: [MicStartFlow.Step] = []
            for _ in 0..<3 {
                steps += readyFirst ? flow.micReady() + flow.gestureConfirmed()
                                    : flow.gestureConfirmed() + flow.micReady()
            }
            XCTAssertEqual(steps.filter { $0 == .startCue }.count, 1)
            XCTAssertEqual(steps.filter { $0 == .reveal }.count, 1)
        }
    }

    // MARK: 失败与松手

    /// 手势没确认就失败：不出声；确认了才报，而且只报失败、不响开始音
    func testFailureWaitsForTheGesture() {
        var flow = MicStartFlow()
        XCTAssertEqual(flow.micFailed(), [])
        XCTAssertEqual(flow.stopRoute, .discard)
        XCTAssertEqual(flow.gestureConfirmed(), [.reportFailure])
        XCTAssertEqual(flow.micReady(), [], "失败之后迟到的就绪不算数")
    }

    func testFailureAfterTheGestureIsReportedAtOnce() {
        var flow = MicStartFlow()
        _ = flow.gestureConfirmed()
        XCTAssertEqual(flow.micFailed(), [.reportFailure])
        XCTAssertEqual(flow.micFailed(), [], "只报一次")
        XCTAssertFalse(flow.preparingDue())
    }

    func testUnconfirmedStopStaysInvisible() {
        XCTAssertEqual(MicStartFlow().stopRoute, .discard)
    }

    // MARK: 开始音在录音里的位置

    func testCueEchoRangeCountsTheAudioBeforeReady() {
        // 就绪那一刻缓冲里已经有 0.1 s；0.4 s 后才确认手势响开始音 → 从 0.5 s 处开始刨
        XCTAssertEqual(MicStartFlow.cueEchoRange(elapsed: 0.4, leadIn: 0.1, gate: 0.35), 8000..<13600)
        XCTAssertEqual(MicStartFlow.cueEchoRange(elapsed: -1, leadIn: 0, gate: 0.35), 0..<5600)
    }

    // MARK: 松开热键意味着什么

    private func release(skill: Bool = false, started: Bool = false, candidate: Bool = true,
                         wasRecording: Bool = false, recording: Bool = false,
                         held: TimeInterval? = 0.2) -> HotkeyManager.ReleaseAction {
        HotkeyManager.releaseAction(skillActive: skill, pressStartedRecording: started,
                                    tapCandidate: candidate, pressedWhileRecording: wasRecording,
                                    isRecording: recording, held: held)
    }

    func testReleaseActionsKeepTheirMeaning() {
        XCTAssertEqual(release(skill: true, recording: true, held: 2), .skillEnd)
        XCTAssertEqual(release(started: true, recording: true), .tapConfirm)
        XCTAssertEqual(release(wasRecording: true, recording: true), .stop)
        XCTAssertEqual(release(wasRecording: true, recording: true, held: 3), .stop)
        XCTAssertEqual(release(candidate: false, recording: true), .none)
        // 处理中轻点：照旧交给 toggle() 去说「处理中」
        XCTAssertEqual(release(), .toggle)
        XCTAssertEqual(release(held: 1), .none)
    }

    /// 按下想停、还没松手麦克风就启动失败了：松手不能反过来开一轮新录音
    func testReleaseAfterTheTakeDiedDoesNotStartANewOne() {
        XCTAssertEqual(release(wasRecording: true, recording: false), .none)
        // 按下时开的录音失败了：松手仍要走确认那条路，错误在那里报
        XCTAssertEqual(release(started: true, recording: false), .tapConfirm)
        // 按住说指令时失败：松手 = 指令结束，phase 已经 idle，控制器那边什么都不做
        XCTAssertEqual(release(skill: true, recording: false, held: 2), .skillEnd)
    }
}
