import AVFoundation
import XCTest
@testable import MicType

/// 操作模式说话时停掉的音乐：结束后接不接着放（纯函数）；以及「麦克风真的来声音了」的判据
final class MusicPauseTests: XCTestCase {

    private let netease = "com.netease.163music"
    private typealias E = MusicPause.Executed

    func testResumesWhenTheRunDidNotTouchPlayback() {
        XCTAssertEqual(MusicPause.decide(executed: [], playerBundleID: netease), .resume, "cancelled before any action")
        XCTAssertEqual(MusicPause.decide(executed: [E(action: .openURL("https://github.com"), frontBundleID: nil),
                                                    E(action: .press(ref: "e3"), frontBundleID: "com.google.Chrome")],
                                         playerBundleID: netease), .resume)
        // 只是把播放器调到前台
        XCTAssertEqual(MusicPause.decide(executed: [E(action: .openApp(name: "网易云音乐"), frontBundleID: nil)],
                                         playerBundleID: netease), .resume)
        // 下一首 / 上一首不决定放还是停
        XCTAssertEqual(MusicPause.decide(executed: [E(action: .media(.next, app: nil), frontBundleID: nil)],
                                         playerBundleID: netease), .resume)
    }

    func testLeavesPlaybackAsTheRunLeftIt() {
        for command in [MediaCommand.play, .pause, .toggle] {
            XCTAssertEqual(MusicPause.decide(executed: [E(action: .media(command, app: nil), frontBundleID: nil)],
                                             playerBundleID: netease), .leave, command.rawValue)
        }
        XCTAssertEqual(MusicPause.decide(executed: [E(action: .playSong(query: "晴天"), frontBundleID: nil)],
                                         playerBundleID: netease), .leave)
        // 在播放器窗口里点过东西（截图点击 / 菜单）
        XCTAssertEqual(MusicPause.decide(executed: [E(action: .openApp(name: "网易云音乐"), frontBundleID: nil),
                                                    E(action: .clickAt(x: 1, y: 2, label: "我喜欢的音乐"),
                                                      frontBundleID: "COM.netease.163music")],
                                         playerBundleID: netease), .leave)
        XCTAssertEqual(MusicPause.decide(executed: [E(action: .menu(path: ["Controls", "Next"]), frontBundleID: netease)],
                                         playerBundleID: netease), .leave)
        // 别的 App 窗口里的界面动作不算
        XCTAssertEqual(MusicPause.decide(executed: [E(action: .clickAt(x: 1, y: 2, label: "x"), frontBundleID: "com.other")],
                                         playerBundleID: netease), .resume)
    }

    func testLiveSignalIgnoresDigitalSilence() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160)!
        pcm.frameLength = 160
        XCTAssertFalse(AudioRecorder.hasSignal(pcm), "Bluetooth call-mode start-up sends exact zeros")
        pcm.floatChannelData![0][80] = 0.00002
        XCTAssertFalse(AudioRecorder.hasSignal(pcm))
        pcm.floatChannelData![0][90] = -0.0002
        XCTAssertTrue(AudioRecorder.hasSignal(pcm), "a real mic's noise floor counts as live")
    }
}
