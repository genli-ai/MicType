import XCTest
@testable import MicType

/// 名字解析：App、设置页、声音设备、播放器、网易云菜单
final class SystemResolutionTests: XCTestCase {

    private func app(_ id: String?, _ path: String, _ names: [String], running: Bool = false) -> SystemAppCandidate {
        SystemAppCandidate(bundleID: id, url: URL(fileURLWithPath: path), names: names, isRunning: running)
    }

    private lazy var catalog: [SystemAppCandidate] = [
        app("com.tencent.xinWeChat", "/Applications/WeChat.app", ["WeChat", "微信"]),
        app("com.apple.Notes", "/System/Applications/Notes.app", ["Notes", "备忘录"]),
        app("com.apple.finder", "/System/Library/CoreServices/Finder.app", ["Finder", "访达"]),
        app("com.google.Chrome", "/Applications/Google Chrome.app", ["Google Chrome"]),
        app("com.google.drivefs", "/Applications/Google Drive.app", ["Google Drive"]),
        app("com.google.docs", "/Applications/Google Docs.app", ["Google Docs"]),
        app("com.microsoft.VSCode", "/Applications/Visual Studio Code.app", ["Visual Studio Code", "Code"]),
        app("com.tencent.weread", "/Applications/微信读书.app", ["微信读书"]),
        app("com.netease.163music", "/Applications/NeteaseMusic.app", ["NeteaseMusic", "网易云音乐"]),
    ]

    private func resolvedID(_ spoken: String) -> String? {
        if case .found(let a) = SystemAppResolver.resolve(spoken, in: catalog) { return a.bundleID }
        return nil
    }

    // MARK: - App

    func testResolvesChineseAndEnglishNames() {
        XCTAssertEqual(resolvedID("微信"), "com.tencent.xinWeChat", "「微信」不能被「微信读书」抢走")
        XCTAssertEqual(resolvedID("WeChat"), "com.tencent.xinWeChat")
        XCTAssertEqual(resolvedID("wechat"), "com.tencent.xinWeChat")
        XCTAssertEqual(resolvedID("备忘录"), "com.apple.Notes")
        XCTAssertEqual(resolvedID("Notes"), "com.apple.Notes")
        XCTAssertEqual(resolvedID("访达"), "com.apple.finder")
        XCTAssertEqual(resolvedID("微信读书"), "com.tencent.weread")
    }

    func testResolvesAliasesAndSuffixes() {
        XCTAssertEqual(resolvedID("Chrome"), "com.google.Chrome")
        XCTAssertEqual(resolvedID("谷歌浏览器"), "com.google.Chrome")
        XCTAssertEqual(resolvedID("vs code"), "com.microsoft.VSCode")
        XCTAssertEqual(resolvedID("网易云"), "com.netease.163music")
        XCTAssertEqual(resolvedID("微信 app"), "com.tencent.xinWeChat")
        XCTAssertEqual(resolvedID("Notes.app"), "com.apple.Notes")
        XCTAssertEqual(resolvedID("Visual"), "com.microsoft.VSCode", "前缀")
    }

    func testAmbiguousAndNotFound() {
        guard case .ambiguous(let names) = SystemAppResolver.resolve("Google", in: catalog) else {
            return XCTFail("Google 有三个")
        }
        XCTAssertEqual(Set(names), ["Google Chrome", "Google Drive", "Google Docs"])
        XCTAssertEqual(SystemAppResolver.resolve("Photoshop", in: catalog), .notFound)
        XCTAssertEqual(SystemAppResolver.resolve("", in: catalog), .notFound)
        XCTAssertEqual(SystemAppResolver.resolve("go", in: catalog), .notFound, "太短不做包含匹配")
    }

    func testAliasForUninstalledAppFallsThrough() {
        // Spotify 在别名表里，但没装：不能硬找出一个别的
        XCTAssertEqual(SystemAppResolver.resolve("Spotify", in: catalog), .notFound)
    }

    func testDedupePrefersRunningCopy() {
        let a = app("com.x", "/Applications/X.app", ["X App"])
        let b = app("com.x", "/Users/t/Applications/X.app", ["X App"], running: true)
        XCTAssertEqual(SystemAppResolver.dedupe([a, b]).map(\.url.path), ["/Users/t/Applications/X.app"])
        guard case .found(let hit) = SystemAppResolver.resolve("X App", in: [a, b]) else { return XCTFail() }
        XCTAssertTrue(hit.isRunning)
    }

    func testNamesAreReadFromRealBundle() throws {
        // 只读：从本机的备忘录包里读中文名（文件不存在的机器上跳过）
        let url = URL(fileURLWithPath: "/System/Applications/Notes.app")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no Notes.app") }
        let names = SystemAppResolver.names(forAppAt: url)
        XCTAssertTrue(names.contains("Notes"))
        XCTAssertTrue(names.contains("备忘录"), "\(names)")
    }

    // MARK: - 设置页

    private func target(_ spoken: String) -> String? { SystemSettingsPanes.lookup(spoken)?.target }

    func testSettingsPaneLookups() {
        XCTAssertEqual(target("蓝牙"), "com.apple.BluetoothSettings")
        XCTAssertEqual(target("Bluetooth settings"), "com.apple.BluetoothSettings")
        XCTAssertEqual(target("蓝牙设置"), "com.apple.BluetoothSettings")
        XCTAssertEqual(target("Wi-Fi"), "com.apple.wifi-settings-extension")
        XCTAssertEqual(target("显示器"), "com.apple.Displays-Settings.extension")
        XCTAssertEqual(target("Privacy & Security"), "com.apple.settings.PrivacySecurity.extension")
        XCTAssertEqual(target("隐私与安全性"), "com.apple.settings.PrivacySecurity.extension")
        XCTAssertEqual(target("Desktop & Dock"), "com.apple.Desktop-Settings.extension")
        XCTAssertEqual(target("辅助功能"), "com.apple.Accessibility-Settings.extension")
        XCTAssertEqual(target("辅助功能权限"), "com.apple.preference.security?Privacy_Accessibility")
        XCTAssertEqual(target("files and folders"), "com.apple.preference.security?Privacy_FilesAndFolders")
        XCTAssertEqual(target("software update"), "com.apple.Software-Update-Settings.extension")
        XCTAssertEqual(target("系统更新"), "com.apple.Software-Update-Settings.extension")
        XCTAssertNil(target("flux capacitor"))
        XCTAssertNil(target(""))
    }

    func testEveryPaneBuildsAValidURL() {
        XCTAssertGreaterThanOrEqual(SystemSettingsPanes.table.count, 27)
        for pane in SystemSettingsPanes.table {
            XCTAssertTrue(pane.url.absoluteString.hasPrefix("x-apple.systempreferences:"), pane.target)
            XCTAssertFalse(pane.aliases.isEmpty, pane.target)
        }
        // 每个别名只指向一页
        var seen: [String: String] = [:]
        for pane in SystemSettingsPanes.table {
            for a in pane.aliases.map(SystemText.normalize) {
                if let other = seen[a], other != pane.target { XCTFail("别名 \(a) 同时指向 \(other) 和 \(pane.target)") }
                seen[a] = pane.target
            }
        }
    }

    // MARK: - 声音设备

    private let devices = [
        SystemAudioDevice(id: 1, name: "MacBook Air Speakers", isBuiltIn: true),
        SystemAudioDevice(id: 2, name: "Gen’s AirPods Pro", isBuiltIn: false),
        SystemAudioDevice(id: 3, name: "DELL U2723QE", isBuiltIn: false),
        SystemAudioDevice(id: 4, name: "Microsoft Teams Audio", isBuiltIn: false),
    ]

    private func deviceID(_ spoken: String, _ list: [SystemAudioDevice]? = nil) -> UInt32? {
        if case .found(let d) = SystemAudioMatcher.match(spoken, devices: list ?? devices) { return d.id }
        return nil
    }

    func testAudioDeviceMatching() {
        XCTAssertEqual(deviceID("AirPods"), 2)
        XCTAssertEqual(deviceID("airpods pro"), 2)
        XCTAssertEqual(deviceID("Gen's AirPods Pro"), 2, "直引号与弯引号都认")
        XCTAssertEqual(deviceID("dell"), 3)
        XCTAssertEqual(deviceID("MacBook Air Speakers"), 1)
        XCTAssertEqual(deviceID("扬声器"), 1)
        XCTAssertEqual(deviceID("电脑"), 1)
        XCTAssertEqual(deviceID("内置扬声器"), 1)
        XCTAssertEqual(deviceID("built-in speakers"), 1)
        XCTAssertNil(deviceID("HomePod"))
        XCTAssertNil(deviceID(""))
    }

    /// 2026-12-15 实机：「LG 显示器」没匹配上「LG Monitor」
    func testAudioMixedLanguageBrandWord() {
        let list = devices + [SystemAudioDevice(id: 7, name: "LG Monitor", isBuiltIn: false)]
        XCTAssertEqual(deviceID("LG 显示器", list), 7)
        XCTAssertEqual(deviceID("Dell 显示器", list), 3)
        XCTAssertEqual(deviceID("MacBook 扬声器", list), 1)
        XCTAssertNil(deviceID("显示器 monitor", list), "通用词不算品牌词")
        let two = [SystemAudioDevice(id: 5, name: "AirPods Pro", isBuiltIn: false),
                   SystemAudioDevice(id: 6, name: "AirPods Max", isBuiltIn: false)]
        XCTAssertNil(deviceID("AirPods 耳机", two), "命中两台不猜")
    }

    func testAudioAmbiguous() {
        let two = [SystemAudioDevice(id: 5, name: "AirPods Pro", isBuiltIn: false),
                   SystemAudioDevice(id: 6, name: "AirPods Max", isBuiltIn: false)]
        guard case .ambiguous = SystemAudioMatcher.match("AirPods", devices: two) else { return XCTFail() }
        XCTAssertEqual(deviceID("AirPods Max", two), 6)
    }

    // MARK: - 播放器

    func testPlayerNames() {
        XCTAssertEqual(SystemMediaPlan.player(named: "网易云"), .netease)
        XCTAssertEqual(SystemMediaPlan.player(named: "网易云音乐 app"), .netease)
        XCTAssertEqual(SystemMediaPlan.player(named: "Apple Music"), .music)
        XCTAssertEqual(SystemMediaPlan.player(named: "音乐"), .music)
        XCTAssertEqual(SystemMediaPlan.player(named: "Spotify"), .spotify)
        XCTAssertNil(SystemMediaPlan.player(named: "Winamp"))
    }

    func testStrategyTable() {
        XCTAssertEqual(SystemMediaPlan.Player.music.strategy, .appleScript)
        XCTAssertEqual(SystemMediaPlan.Player.spotify.strategy, .appleScript)
        XCTAssertEqual(SystemMediaPlan.Player.netease.strategy, .menuPress)
        XCTAssertEqual(SystemMediaPlan.appleScriptVerb(.toggle), "playpause")
        XCTAssertEqual(SystemMediaPlan.appleScriptVerb(.next), "next track")
        XCTAssertEqual(SystemMediaPlan.appleScriptVerb(.previous), "previous track")
    }

    func testPlayerChoice() {
        let music = "com.apple.Music", ne = "com.netease.163music", sp = "com.spotify.client"
        XCTAssertEqual(SystemMediaPlan.choose(explicit: nil, running: [], frontmost: nil, playing: nil), .noneRunning)
        XCTAssertEqual(SystemMediaPlan.choose(explicit: nil, running: ["com.apple.Safari"], frontmost: nil, playing: nil), .noneRunning)
        XCTAssertEqual(SystemMediaPlan.choose(explicit: nil, running: [ne], frontmost: nil, playing: nil), .player(.netease))
        // 多个在跑：在出声的优先
        XCTAssertEqual(SystemMediaPlan.choose(explicit: nil, running: [music, ne], frontmost: music, playing: [.netease]), .player(.netease))
        // 都没出声：前台的优先
        XCTAssertEqual(SystemMediaPlan.choose(explicit: nil, running: [music, ne], frontmost: ne, playing: []), .player(.netease))
        // 都不是：固定顺序
        XCTAssertEqual(SystemMediaPlan.choose(explicit: nil, running: [sp, ne], frontmost: nil, playing: []), .player(.netease))
        // 点了名就听点名的，哪怕它没在跑
        XCTAssertEqual(SystemMediaPlan.choose(explicit: "Spotify", running: [ne], frontmost: nil, playing: [.netease]), .player(.spotify))
        XCTAssertEqual(SystemMediaPlan.choose(explicit: "Winamp", running: [ne], frontmost: nil, playing: nil), .unknownPlayer)
        XCTAssertTrue(SystemMediaPlan.needsPlayingState(explicit: nil, running: [music, ne]))
        XCTAssertFalse(SystemMediaPlan.needsPlayingState(explicit: nil, running: [music]))
        XCTAssertFalse(SystemMediaPlan.needsPlayingState(explicit: "Music", running: [music, ne]))
    }

    func testNetEaseMenuDecisionsEnglishAndChinese() {
        let paused = ["Play", "Next", "Previous"]
        let playing = ["Pause", "Next", "Previous"]
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.play, available: paused), .press("Play"))
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.play, available: playing), .alreadyDone)
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.pause, available: playing), .press("Pause"))
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.pause, available: paused), .alreadyDone)
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.toggle, available: paused), .press("Play"))
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.next, available: paused), .press("Next"))
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.previous, available: playing), .press("Previous"))

        let zh = ["暂停", "下一个", "上一个"]
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.pause, available: zh), .press("暂停"))
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.next, available: zh), .press("下一个"))
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.previous, available: ["上一首"]), .press("上一首"))
        XCTAssertEqual(SystemMediaPlan.neteaseDecision(.next, available: []), .notFound)
        XCTAssertTrue(SystemMediaPlan.neteaseIsPlaying(zh))
        XCTAssertFalse(SystemMediaPlan.neteaseIsPlaying(paused))
        XCTAssertEqual(Set(SystemMediaPlan.neteaseMenuTitles), ["Controls", "控制"])
    }
}
