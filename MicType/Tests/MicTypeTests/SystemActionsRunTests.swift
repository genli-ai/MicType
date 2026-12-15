import XCTest
import CoreGraphics
@testable import MicType

/// 假的「动手」层：只记录调用、按预设返回，绝不碰真机状态
final class FakeSystemEffects: SystemEffects {
    var apps: [SystemAppCandidate] = []
    var running: [String] = []
    var frontmost: String?
    var files: [String: SystemFileInfo] = [:]
    var spotlightHits: [SystemSpotlightHit]? = []
    var screenList: [SystemScreenGeometry] = [
        SystemScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                             visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875)),
    ]
    var window: SystemFocusedWindow = .noWindow
    var devices: [SystemAudioDevice] = []
    var defaultDevice: UInt32?
    var scriptResult: SystemScriptResult = .ok("ok")
    var scriptResults: [SystemScriptResult] = []
    var menuTitles: [String]?
    /// 前几次读菜单读不到（App 还没就绪）
    var menuUnreadableReads = 0
    /// 按了之后菜单那一项跟着变（播放 ↔ 暂停），像真的网易云
    var menuFlipsOnPress = true
    /// 每次问「在不在出声」依次回这些；用完了回 audioAfter
    var audioReads: [Bool?] = []
    var audioAfter: Bool? = nil
    var slept: TimeInterval = 0
    var handlerInstalled = true
    var eventResult: SystemEventSaveResult = .saved
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var homeDirectory = URL(fileURLWithPath: "/Users/tester", isDirectory: true)

    // 记录
    var openedApps: [URL] = []
    var openedURLs: [URL] = []
    var spotlightQueries: [(String, URL)] = []
    var setFrames: [CGRect] = []
    var setDevice: UInt32?
    var scripts: [String] = []
    var pressed: [String] = []
    var savedReminders: [SystemReminderPlan] = []
    var savedEvents: [SystemEventPlan] = []

    func appCatalog() -> [SystemAppCandidate] { apps }
    func openApplication(at url: URL) -> Bool { openedApps.append(url); return true }
    func runningBundleIDs() -> [String] { running }
    func frontmostBundleID() -> String? { frontmost }
    func openURL(_ url: URL) -> Bool { openedURLs.append(url); return true }
    func hasHandler(for url: URL) -> Bool { handlerInstalled }
    func fileInfo(atPath path: String) -> SystemFileInfo? { files[path] }
    func spotlight(query: String, scope: URL) -> [SystemSpotlightHit]? {
        spotlightQueries.append((query, scope)); return spotlightHits
    }
    func screens() -> [SystemScreenGeometry] { screenList }
    func focusedWindow() -> SystemFocusedWindow { window }
    func setWindowFrame(_ frame: CGRect, token: AnyObject) -> Bool { setFrames.append(frame); return true }
    func outputDevices() -> [SystemAudioDevice] { devices }
    func defaultOutputDeviceID() -> UInt32? { defaultDevice }
    func setDefaultOutputDevice(_ id: UInt32) -> Bool { setDevice = id; return true }
    func runAppleScript(_ source: String, timeout: TimeInterval) -> SystemScriptResult {
        scripts.append(source)
        return scriptResults.isEmpty ? scriptResult : scriptResults.removeFirst()
    }
    func menuItemTitles(bundleID: String, menuTitles: [String]) -> [String]? {
        if menuUnreadableReads > 0 { menuUnreadableReads -= 1; return nil }
        return self.menuTitles
    }
    func pressMenuItem(bundleID: String, menuTitles: [String], itemTitle: String) -> SystemMenuPressResult {
        pressed.append(itemTitle)
        if menuFlipsOnPress, let titles = self.menuTitles {
            self.menuTitles = titles.map { $0 == "Play" ? "Pause" : $0 == "Pause" ? "Play" : $0 }
        }
        return .pressed
    }
    func isOutputtingAudio(bundleID: String) -> Bool? {
        audioReads.isEmpty ? audioAfter : audioReads.removeFirst()
    }
    func sleep(_ seconds: TimeInterval) { slept += seconds }
    func saveReminder(_ plan: SystemReminderPlan) -> SystemEventSaveResult { savedReminders.append(plan); return eventResult }
    func saveEvent(_ plan: SystemEventPlan) -> SystemEventSaveResult { savedEvents.append(plan); return eventResult }
}

final class SystemActionsRunTests: XCTestCase {

    private var savedLanguage: AppLanguage!
    override func setUp() { savedLanguage = L10n.shared.language }
    override func tearDown() { L10n.shared.language = savedLanguage }

    private func isDone(_ o: ActionOutcome) -> Bool { if case .done = o { return true }; return false }
    private func isFailed(_ o: ActionOutcome) -> Bool { if case .failed = o { return true }; return false }
    private func isRefused(_ o: ActionOutcome) -> Bool { if case .refused = o { return true }; return false }

    // MARK: - 归属

    func testHandlesOnlySystemActions() {
        XCTAssertTrue(SystemActions.handles(.openApp(name: "x")))
        XCTAssertTrue(SystemActions.handles(.handoffToClaude(prompt: "x")))
        XCTAssertFalse(SystemActions.handles(.menu(path: ["File", "New"])))
        XCTAssertFalse(SystemActions.handles(.shortcut(keys: "cmd+t")))
        XCTAssertFalse(SystemActions.handles(.press(ref: "e1")))
        XCTAssertFalse(SystemActions.handles(.setValue(ref: "e1", text: "x")))
        XCTAssertFalse(SystemActions.handles(.say("hi")))
    }

    func testNotMineIsRefusedWithoutSideEffects() {
        let fake = FakeSystemEffects()
        let outcome = SystemActions(effects: fake).run(.press(ref: "e1"))
        XCTAssertTrue(isRefused(outcome))
        XCTAssertTrue(fake.openedURLs.isEmpty && fake.scripts.isEmpty && fake.pressed.isEmpty)
    }

    func testPerformCompletesOnMainQueue() {
        let fake = FakeSystemEffects()
        let exp = expectation(description: "completion")
        SystemActions(effects: fake).perform(.openURL("https://example.com")) { outcome in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(self.isDone(outcome))
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
    }

    // MARK: - 开 App

    func testOpenAppByChineseAlias() {
        let fake = FakeSystemEffects()
        fake.apps = [SystemAppCandidate(bundleID: "com.tencent.xinWeChat",
                                        url: URL(fileURLWithPath: "/Applications/WeChat.app"), names: ["WeChat"])]
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.openApp(name: "微信"))))
        XCTAssertEqual(fake.openedApps.map(\.path), ["/Applications/WeChat.app"])
    }

    func testOpenAppAmbiguousDoesNotOpen() {
        let fake = FakeSystemEffects()
        fake.apps = ["Google Docs", "Google Sheets"].map {
            SystemAppCandidate(bundleID: "x.\($0)", url: URL(fileURLWithPath: "/Applications/\($0).app"), names: [$0])
        }
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.openApp(name: "Google"))))
        XCTAssertTrue(fake.openedApps.isEmpty)
    }

    // MARK: - 网址

    func testOpenURLRefusesNonWebSchemes() {
        for raw in ["file:///etc/passwd", "javascript:alert(1)", "ftp://example.com", "x-apple.systempreferences:com.apple.Sound-Settings.extension",
                    "claude://claude.ai/new", "example.com", "", "https://"] {
            let fake = FakeSystemEffects()
            XCTAssertTrue(isRefused(SystemActions(effects: fake).run(.openURL(raw))), raw)
            XCTAssertTrue(fake.openedURLs.isEmpty, raw)
        }
    }

    func testOpenURLAcceptsHTTPAndHTTPS() {
        for raw in ["https://example.com/a?b=1", "HTTP://Example.com", "  https://claude.ai  "] {
            let fake = FakeSystemEffects()
            XCTAssertTrue(isDone(SystemActions(effects: fake).run(.openURL(raw))), raw)
            XCTAssertEqual(fake.openedURLs.count, 1)
        }
    }

    // MARK: - 文件

    func testOpenPathRefusesScriptsEvenIfTheyExist() {
        let fake = FakeSystemEffects()
        fake.files["/Users/tester/Desktop/run.command"] = SystemFileInfo(isDirectory: false, isPackage: false, isExecutable: true)
        XCTAssertTrue(isRefused(SystemActions(effects: fake).run(.openPath(query: "~/Desktop/run.command"))))
        XCTAssertTrue(fake.openedURLs.isEmpty)
    }

    func testOpenPathMissingFails() {
        let fake = FakeSystemEffects()
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.openPath(query: "/nope/x.pdf"))))
    }

    func testOpenKnownFolder() {
        let fake = FakeSystemEffects()
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.openPath(query: "下载文件夹"))))
        XCTAssertEqual(fake.openedURLs.first?.path, "/Users/tester/Downloads")
    }

    func testSpotlightPicksMostRecentOpenableHit() {
        let fake = FakeSystemEffects()
        let old = "/Users/tester/Downloads/old.pdf", new = "/Users/tester/Downloads/new.pdf"
        let installer = "/Users/tester/Downloads/newest.dmg"
        fake.spotlightHits = [
            SystemSpotlightHit(path: old, date: Date(timeIntervalSince1970: 100)),
            SystemSpotlightHit(path: new, date: Date(timeIntervalSince1970: 200)),
            SystemSpotlightHit(path: installer, date: Date(timeIntervalSince1970: 300)),
        ]
        let plain = SystemFileInfo(isDirectory: false, isPackage: false, isExecutable: false)
        fake.files = [old: plain, new: plain, installer: plain]
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.openPath(query: "the PDF I downloaded yesterday"))))
        XCTAssertEqual(fake.openedURLs.map(\.path), [new])
        XCTAssertEqual(fake.spotlightQueries.first?.1.path, "/Users/tester/Downloads")
    }

    func testSpotlightNoHitFails() {
        let fake = FakeSystemEffects()
        fake.spotlightHits = []
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.openPath(query: "latest screenshot"))))
        fake.spotlightHits = nil
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.openPath(query: "latest screenshot"))))
    }

    func testVagueQueryDoesNotSearch() {
        let fake = FakeSystemEffects()
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.openPath(query: "那个文件"))))
        XCTAssertTrue(fake.spotlightQueries.isEmpty)
    }

    // MARK: - 设置

    func testOpenSettingsKnownAndUnknown() {
        let fake = FakeSystemEffects()
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.openSettings(pane: "蓝牙"))))
        XCTAssertEqual(fake.openedURLs.first?.absoluteString, "x-apple.systempreferences:com.apple.BluetoothSettings")
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.openSettings(pane: "flux capacitor"))))
        XCTAssertEqual(fake.openedApps.first, SystemActions.systemSettingsAppURL)
    }

    /// 2026-12-15 真机：「打开系统设置」模型给 pane "System Settings"，悬浮窗却说「没认出这一页」
    func testOpenSettingsNamedAsTheAppItselfIsNotUnknown() {
        for pane in ["System Settings", "系统设置", "settings", ""] {
            let fake = FakeSystemEffects()
            let outcome = SystemActions(effects: fake).run(.openSettings(pane: pane))
            XCTAssertEqual(outcome, .done(tr("已打开系统设置", "Opened System Settings")), pane)
            XCTAssertEqual(fake.openedApps.first, SystemActions.systemSettingsAppURL)
        }
        XCTAssertFalse(SystemActions.namesSettingsItself("蓝牙"))
    }

    // MARK: - 窗口

    func testWindowStates() {
        let fake = FakeSystemEffects()
        let actions = SystemActions(effects: fake)
        fake.window = .ownApp
        XCTAssertTrue(isRefused(actions.run(.window(.leftHalf))))
        fake.window = .noWindow
        XCTAssertTrue(isFailed(actions.run(.window(.leftHalf))))
        fake.window = .noPermission
        XCTAssertTrue(isFailed(actions.run(.window(.leftHalf))))
        XCTAssertTrue(fake.setFrames.isEmpty)
        fake.window = .window(frame: CGRect(x: 100, y: 100, width: 800, height: 600), token: NSObject())
        XCTAssertTrue(isDone(actions.run(.window(.leftHalf))))
        XCTAssertEqual(fake.setFrames, [CGRect(x: 0, y: 25, width: 720, height: 875)])
        XCTAssertTrue(isFailed(actions.run(.window(.nextScreen))), "只有一块屏")
    }

    // MARK: - 音频

    func testAudioSwitch() {
        let fake = FakeSystemEffects()
        fake.devices = [SystemAudioDevice(id: 1, name: "MacBook Air Speakers", isBuiltIn: true),
                        SystemAudioDevice(id: 7, name: "Gen’s AirPods Pro", isBuiltIn: false)]
        fake.defaultDevice = 1
        let actions = SystemActions(effects: fake)
        XCTAssertTrue(isDone(actions.run(.audioOutput(name: "AirPods"))))
        XCTAssertEqual(fake.setDevice, 7)
        fake.setDevice = nil
        XCTAssertTrue(isDone(actions.run(.audioOutput(name: "扬声器"))))
        XCTAssertNil(fake.setDevice, "已经是默认设备时不用再设")
        XCTAssertTrue(isFailed(actions.run(.audioOutput(name: "Sonos Kitchen"))))
    }

    func testAudioNotFoundMessageListsNoDeviceNames() {
        L10n.shared.language = .en
        let fake = FakeSystemEffects()
        fake.devices = [SystemAudioDevice(id: 7, name: "Gen’s AirPods Pro", isBuiltIn: false)]
        guard case .failed(let msg) = SystemActions(effects: fake).run(.audioOutput(name: "HomePod")) else {
            return XCTFail()
        }
        XCTAssertFalse(msg.contains("AirPods"))
    }

    // MARK: - 播放

    func testMediaNetEaseUsesMenuPress() {
        let fake = FakeSystemEffects()
        fake.running = ["com.netease.163music"]
        fake.menuTitles = ["Play", "Next", "Previous"]
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.media(.next, app: nil))))
        XCTAssertEqual(fake.pressed, ["Next"])
        XCTAssertTrue(fake.scripts.isEmpty)
    }

    // MARK: - 播放要确认真的出声（2026-12-15：报了「开始播放」却没声音）

    private func netease(_ titles: [String]? = ["Play", "Next", "Previous"]) -> FakeSystemEffects {
        let fake = FakeSystemEffects()
        fake.running = ["com.netease.163music"]
        fake.menuTitles = titles
        return fake
    }

    func testNetEasePlayIsDoneOnlyWhenSoundComesOut() {
        let fake = netease()
        fake.audioReads = [false, false, true]
        L10n.shared.language = .en
        XCTAssertEqual(SystemActions(effects: fake).run(.media(.play, app: nil)), .done("NetEase Music: playing"))
        XCTAssertEqual(fake.pressed, ["Play"])
        XCTAssertEqual(fake.slept, 0.2, accuracy: 0.001)
    }

    func testNetEasePlayWithoutSoundSaysSoPlainly() {
        let fake = netease()
        fake.audioAfter = false
        L10n.shared.language = .en
        let outcome = SystemActions(effects: fake).run(.media(.play, app: nil))
        XCTAssertEqual(outcome, .failed("Pressed play in NetEase Music, but no sound came out"))
        XCTAssertLessThanOrEqual(fake.slept, SystemActions.audioConfirmWait + 0.001)
    }

    func testNetEasePlayWhenTheSignalIsUnreadableIsNotClaimedAsPlaying() {
        let fake = netease()
        fake.audioAfter = nil
        L10n.shared.language = .en
        XCTAssertEqual(SystemActions(effects: fake).run(.media(.play, app: nil)),
                       .done("Pressed play in NetEase Music; couldn't confirm sound"))
    }

    func testNetEaseMenuSaysPlayingButSilentIsNotDone() {
        let fake = netease(["Pause", "Next", "Previous"])
        fake.audioAfter = false
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.media(.play, app: nil))))
        XCTAssertTrue(fake.pressed.isEmpty, "never toggles it off by guessing")
        fake.audioAfter = true
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.media(.play, app: nil))))
    }

    func testNetEaseWaitsForTheMenuBarAfterOpening() {
        let fake = netease()
        fake.menuUnreadableReads = 5
        fake.audioAfter = true
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.media(.play, app: nil))))
        XCTAssertEqual(fake.slept, 0.5, accuracy: 0.001)
        // 一直读不到：有上限，照实说
        let never = netease()
        never.menuUnreadableReads = 1000
        XCTAssertTrue(isFailed(SystemActions(effects: never).run(.media(.play, app: nil))))
        XCTAssertLessThanOrEqual(never.slept, SystemActions.menuReadyWait + 0.001)
        XCTAssertTrue(never.pressed.isEmpty)
    }

    func testNetEasePauseIsConfirmedByTheMenuNotBySound() {
        let fake = netease(["Pause", "Next", "Previous"])
        fake.audioAfter = true   // 暂停后出声信号要几秒才落：不能拿它判
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.media(.pause, app: nil))))
        let stuck = netease(["Pause", "Next", "Previous"])
        stuck.menuFlipsOnPress = false
        XCTAssertTrue(isFailed(SystemActions(effects: stuck).run(.media(.pause, app: nil))))
        XCTAssertLessThanOrEqual(stuck.slept, SystemActions.menuConfirmWait + 0.001)
    }

    func testNetEaseNextWhileNothingPlaysIsHonest() {
        let fake = netease()
        fake.audioAfter = false
        L10n.shared.language = .en
        XCTAssertEqual(SystemActions(effects: fake).run(.media(.next, app: nil)),
                       .done("NetEase Music: skipped, but nothing is playing"))
    }

    func testMusicPlayIsCheckedAgainstPlayerState() {
        let fake = FakeSystemEffects()
        fake.running = ["com.apple.Music"]
        fake.scriptResults = [.ok("ok"), .ok("paused")]
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.media(.play, app: nil))))
        fake.scriptResults = [.ok("ok"), .ok("playing")]
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.media(.play, app: nil))))
    }

    func testMediaMusicUsesAppleScript() {
        let fake = FakeSystemEffects()
        fake.running = ["com.apple.Music"]
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.media(.pause, app: nil))))
        XCTAssertEqual(fake.scripts.count, 1)
        XCTAssertTrue(fake.scripts[0].contains("tell application id \"com.apple.Music\""))
        XCTAssertTrue(fake.scripts[0].contains("pause"))
    }

    func testMediaPrefersThePlayerThatIsPlaying() {
        let fake = FakeSystemEffects()
        fake.running = ["com.apple.Music", "com.netease.163music"]
        fake.menuTitles = ["Pause", "Next", "Previous"]   // 网易云在播
        fake.scriptResults = [.ok("paused"), .ok("ok")]    // Music 没在播；第二条是真正的命令（不该被用到）
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.media(.pause, app: nil))))
        XCTAssertEqual(fake.pressed, ["Pause"])
    }

    func testMediaNoPlayerRunningFails() {
        let fake = FakeSystemEffects()
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.media(.play, app: nil))))
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.media(.play, app: "Winamp"))))
    }

    func testAutomationDeniedMessage() {
        L10n.shared.language = .en
        let fake = FakeSystemEffects()
        fake.running = ["com.apple.Music"]
        fake.scriptResult = .error(code: -1743)
        guard case .failed(let msg) = SystemActions(effects: fake).run(.media(.play, app: nil)) else { return XCTFail() }
        XCTAssertTrue(msg.contains("Automation"))
    }

    // MARK: - 点歌 / 备忘录

    func testPlaySongNoHitSaysLocalLibraryOnly() {
        L10n.shared.language = .en
        let fake = FakeSystemEffects()
        fake.scriptResult = .ok("")
        guard case .failed(let msg) = SystemActions(effects: fake).run(.playSong(query: "Yesterday")) else { return XCTFail() }
        XCTAssertTrue(msg.contains("library"))
        fake.scriptResult = .ok("Yesterday")
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.playSong(query: "Yesterday"))))
    }

    func testPlaySongQueryIsEscaped() {
        let fake = FakeSystemEffects()
        _ = SystemActions(effects: fake).run(.playSong(query: "a\" & do shell script \"rm -rf ~"))
        XCTAssertTrue(fake.scripts[0].contains(#"for "a\" & do shell script \"rm -rf ~")"#))
    }

    func testEmptyNoteFails() {
        let fake = FakeSystemEffects()
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.note(title: nil, body: "  "))))
        XCTAssertTrue(fake.scripts.isEmpty)
    }

    // MARK: - 提醒 / 日程

    func testReminderBadDateNeverSaves() {
        let fake = FakeSystemEffects()
        XCTAssertTrue(isFailed(SystemActions(effects: fake).run(.reminder(title: "Passport", due: "tomorrow 9am"))))
        XCTAssertTrue(fake.savedReminders.isEmpty)
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.reminder(title: "Passport", due: "2026-12-16T09:00"))))
        XCTAssertEqual(fake.savedReminders.count, 1)
    }

    func testEventDeniedTellsWhereToEnable() {
        L10n.shared.language = .en
        let fake = FakeSystemEffects()
        fake.eventResult = .denied
        guard case .failed(let msg) = SystemActions(effects: fake).run(.calendarEvent(title: "Lunch", start: "2026-12-16T12:00", end: nil)) else {
            return XCTFail()
        }
        XCTAssertTrue(msg.contains("Privacy"))
        XCTAssertEqual(fake.savedEvents.first.map { $0.end.timeIntervalSince($0.start) }, 3600)
    }

    // MARK: - Claude

    func testHandoffFallsBackToWeb() {
        let fake = FakeSystemEffects()
        fake.handlerInstalled = false
        XCTAssertTrue(isDone(SystemActions(effects: fake).run(.handoffToClaude(prompt: "hello"))))
        XCTAssertEqual(fake.openedURLs.first?.scheme, "https")
        fake.handlerInstalled = true
        fake.openedURLs = []
        _ = SystemActions(effects: fake).run(.handoffToClaude(prompt: "hello"))
        XCTAssertEqual(fake.openedURLs.first?.scheme, "claude")
    }

    // MARK: - 悬浮窗文案长度

    func testOutcomeMessagesFitTheOverlay() {
        for lang in [AppLanguage.zh, .en] {
            L10n.shared.language = lang
            let limit = lang == .zh ? 24 : 50
            var messages = WindowPlacement.allCases.map(SystemActions.windowMessage)
            for player in SystemMediaPlan.Player.allCases {
                messages += MediaCommand.allCases.map { SystemActions.mediaMessage($0, player) }
            }
            for code in [-1743, -600, -1712, -1] {
                if case .failed(let m) = SystemActions.scriptFailure(.error(code: code), app: tr("备忘录", "Notes")) { messages.append(m) }
            }
            // 跑一遍各条失败路径，收集真实文案
            let fake = FakeSystemEffects()
            let a = SystemActions(effects: fake)
            let samples: [DesktopAction] = [
                .openApp(name: "Nonexistent App Name"), .openURL("ftp://x"), .openPath(query: "/nope"),
                .openPath(query: "某个东西"), .openPath(query: "~/a.command"), .openSettings(pane: "nothing"),
                .window(.center), .audioOutput(name: "x"), .media(.play, app: nil), .playSong(query: ""),
                .note(title: nil, body: ""), .reminder(title: "", due: nil), .reminder(title: "a", due: "bad"),
                .calendarEvent(title: "a", start: "2026-12-16T10:00", end: "2026-12-16T09:00"),
                .handoffToClaude(prompt: String(repeating: "a", count: 5000)),
            ]
            for s in samples {
                switch a.run(s) {
                case .done(let m), .failed(let m), .refused(let m), .stoppedBeforeFinalStep(let m): messages.append(m)
                }
            }
            for m in messages {
                XCTAssertLessThanOrEqual(m.count, limit, "\(lang): \(m)")
                if lang == .en { XCTAssertFalse(CJKSourceScanner.containsFlagged(m), m) }
            }
        }
    }

    /// 真机：开网易云 → 播放（生产路径，含出声确认）→ 两秒内暂停。会出一小段声音。
    /// 只在 MICTYPE_LIVE_NETEASE=1 时跑（xcodebuild 传 TEST_RUNNER_MICTYPE_LIVE_NETEASE=1）
    func testLiveNetEaseOpenPlayPause() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MICTYPE_LIVE_NETEASE"] == "1", "live only")
        let actions = SystemActions(effects: SystemLiveEffects())
        func timed(_ action: DesktopAction) -> String {
            let t0 = Date()
            let outcome = actions.run(action)
            return "\(SystemActions.kind(action)) -> \(outcome) ms=\(Int(Date().timeIntervalSince(t0) * 1000))"
        }
        print("NETEASE-LIVE " + timed(.openApp(name: "网易云音乐")))
        print("NETEASE-LIVE " + timed(.media(.play, app: "网易云音乐")))
        Thread.sleep(forTimeInterval: 1.0)
        print("NETEASE-LIVE " + timed(.media(.pause, app: "网易云音乐")))
    }
}
