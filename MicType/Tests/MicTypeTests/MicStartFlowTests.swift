import CoreAudio
import XCTest
@testable import MicType

/// 选麦克风、开始音 / 准备提示的时机、松手去向——三块纯函数。
final class MicStartFlowTests: XCTestCase {

    // MARK: 用哪只麦克风

    func testBluetoothDefaultMovesToTheBuiltInMicrophone() {
        for transport in [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE] {
            XCTAssertTrue(MicRoute.shouldUseBuiltIn(defaultTransport: transport, hasBuiltInInput: true,
                                                    lidClosed: false))
            // Mac mini 没有内建麦克风；合着盖的笔记本内建麦克风是断开的
            XCTAssertFalse(MicRoute.shouldUseBuiltIn(defaultTransport: transport, hasBuiltInInput: false,
                                                     lidClosed: false))
            XCTAssertFalse(MicRoute.shouldUseBuiltIn(defaultTransport: transport, hasBuiltInInput: true,
                                                     lidClosed: true))
        }
    }

    /// 拿不准（查不到 / 未知 / 用户自己接的 USB 麦克风、声卡、虚拟设备）一律尊重系统默认
    func testAnythingElseKeepsTheSystemDefault() {
        let others: [UInt32?] = [nil, kAudioDeviceTransportTypeUnknown, kAudioDeviceTransportTypeBuiltIn,
                                 kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeAggregate,
                                 kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAirPlay]
        for transport in others {
            XCTAssertFalse(MicRoute.shouldUseBuiltIn(defaultTransport: transport, hasBuiltInInput: true,
                                                     lidClosed: false), MicRoute.name(transport))
        }
    }

    func testRouteLogNames() {
        XCTAssertEqual(MicRoute.name(nil), "unknown")
        XCTAssertEqual(MicRoute.name(kAudioDeviceTransportTypeBluetooth), "bluetooth")
        let route = MicRoute(redirectTo: 7, inputName: "builtin", defaultName: "bluetooth", lidClosed: false)
        XCTAssertTrue(route.rerouted)
        XCTAssertFalse(route.withoutRedirect.rerouted)
        XCTAssertEqual(route.withoutRedirect.inputName, "bluetooth")
    }

    /// 在这台机器上真查一遍，只要求不崩、不改道（开发机的默认输入不会恰好是蓝牙；是的话跳过）
    func testCurrentRouteIsQueryable() throws {
        let route = MicRoute.current()
        try XCTSkipIf(route.defaultName.hasPrefix("bluetooth"), "默认输入正好是蓝牙")
        XCTAssertFalse(route.rerouted)
        XCTAssertEqual(route.inputName, route.defaultName)
    }

    // MARK: 装 tap 的采样率（错一次就是 NSException 崩溃）

    func testTapRateFollowsTheHardware() {
        // 换设备之后 outputFormat 还停在蓝牙的 16k
        let hardware = MicFormat(sampleRate: 48000, channels: 1)
        let stale = MicFormat(sampleRate: 16000, channels: 1)
        XCTAssertEqual(MicTapFormat.rerouted(hardware: hardware, output: stale, nominalRate: 48000), hardware)
        XCTAssertEqual(MicTapFormat.systemDefault(hardware: hardware, output: stale), hardware)
    }

    func testRerouteIsAbandonedWhenRatesDisagree() {
        let hardware = MicFormat(sampleRate: 16000, channels: 1)
        XCTAssertNil(MicTapFormat.rerouted(hardware: hardware, output: hardware, nominalRate: 48000))
        XCTAssertNil(MicTapFormat.rerouted(hardware: hardware, output: hardware, nominalRate: nil))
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
        XCTAssertThrowsError(try capture.open(redirectTo: nil, deliver: { _ in })) { error in
            XCTAssertEqual((error as? MTError)?.message, UserMessage.noMicrophone)
        }
        capture.close()
        XCTAssertFalse(capture.isRunning)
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
