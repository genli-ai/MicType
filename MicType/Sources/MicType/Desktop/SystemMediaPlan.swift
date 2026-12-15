import Foundation

/// 播放控制：挑哪个播放器、用什么办法。纯函数。
enum SystemMediaPlan {

    enum Player: String, CaseIterable, Equatable {
        case music, netease, spotify

        var bundleID: String {
            switch self {
            case .music: return "com.apple.Music"
            case .netease: return "com.netease.163music"
            case .spotify: return "com.spotify.client"
            }
        }

        var displayName: String {
            switch self {
            case .music: return tr("音乐", "Music")
            case .netease: return tr("网易云音乐", "NetEase Music")
            case .spotify: return "Spotify"
            }
        }

        /// 每个播放器用什么办法控制
        var strategy: Strategy {
            switch self {
            // 实测：Music 认 AppleScript 的 play / pause / next track / previous track
            case .music, .spotify: return .appleScript
            // 实测：网易云没有脚本字典、窗口读不到，但菜单栏「Controls」里的项能 AXPress
            case .netease: return .menuPress
            }
        }

        init?(bundleID: String) {
            guard let p = Player.allCases.first(where: { $0.bundleID.lowercased() == bundleID.lowercased() }) else { return nil }
            self = p
        }
    }

    enum Strategy: Equatable {
        case appleScript
        case menuPress
    }

    enum Choice: Equatable {
        case player(Player)
        /// 用户点名的播放器我们不认识
        case unknownPlayer
        /// 一个已知播放器都没在跑
        case noneRunning
    }

    private static let playerAliases = SystemAliasTables.parse(SystemAliasTables.playerText)

    static func player(named spoken: String) -> Player? {
        let q = SystemText.normalize(spoken)
        guard !q.isEmpty else { return nil }
        for row in playerAliases where row.aliases.contains(where: { SystemText.normalize($0) == q }) {
            return Player(rawValue: row.key)
        }
        // 「网易云音乐 App」「Spotify 播放器」这类带尾巴的
        var best: (Player, Int)?
        for row in playerAliases {
            for a in row.aliases {
                let n = SystemText.normalize(a)
                if SystemText.longEnoughForContains(n), q.contains(n), n.count > (best?.1 ?? 0),
                   let p = Player(rawValue: row.key) { best = (p, n.count) }
            }
        }
        return best?.0
    }

    /// 挑播放器：点了名就用点名的；否则在跑的里面，正在出声的 > 前台的 > 固定顺序（Music、网易云、Spotify）。
    /// playing 只在有多个候选时才需要（读状态要多一次脚本 / AX 往返），传 nil 表示没读
    static func choose(explicit: String?,
                       running: [String],
                       frontmost: String?,
                       playing: Set<Player>?) -> Choice {
        if let explicit, !explicit.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let p = player(named: explicit) else { return .unknownPlayer }
            return .player(p)
        }
        let runningPlayers = Player.allCases.filter { p in running.contains { $0.lowercased() == p.bundleID.lowercased() } }
        guard !runningPlayers.isEmpty else { return .noneRunning }
        if runningPlayers.count == 1 { return .player(runningPlayers[0]) }
        if let playing, let p = runningPlayers.first(where: { playing.contains($0) }) { return .player(p) }
        if let frontmost, let p = Player(bundleID: frontmost), runningPlayers.contains(p) { return .player(p) }
        return .player(runningPlayers[0])
    }

    /// 需不需要先读「谁在出声」
    static func needsPlayingState(explicit: String?, running: [String]) -> Bool {
        if let explicit, !explicit.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        return Player.allCases.filter { p in running.contains { $0.lowercased() == p.bundleID.lowercased() } }.count > 1
    }

    // MARK: - AppleScript 播放器

    static func appleScriptVerb(_ command: MediaCommand) -> String {
        switch command {
        case .play: return "play"
        case .pause: return "pause"
        case .toggle: return "playpause"
        case .next: return "next track"
        case .previous: return "previous track"
        }
    }

    // MARK: - 网易云：菜单项

    private static let neteaseTable = SystemAliasTables.lookup(SystemAliasTables.neteaseMenuText)
    static var neteaseMenuTitles: [String] { neteaseTable["menu"] ?? [] }

    enum MenuDecision: Equatable {
        case press(String)
        /// 已经是想要的状态（说「播放」时它在播）
        case alreadyDone
        case notFound
    }

    /// 网易云的「播放」项在播放时会变成「暂停」——所以先看菜单里现在是哪个
    static func neteaseDecision(_ command: MediaCommand, available: [String]) -> MenuDecision {
        func find(_ key: String) -> String? {
            let wanted = (neteaseTable[key] ?? []).map(SystemText.normalize)
            return available.first { wanted.contains(SystemText.normalize($0)) }
        }
        switch command {
        case .play:
            if let t = find("play") { return .press(t) }
            if find("pause") != nil { return .alreadyDone }
            if let t = find("toggle") { return .press(t) }
        case .pause:
            if let t = find("pause") { return .press(t) }
            if find("play") != nil { return .alreadyDone }
            if let t = find("toggle") { return .press(t) }
        case .toggle:
            if let t = find("toggle") ?? find("pause") ?? find("play") { return .press(t) }
        case .next:
            if let t = find("next") { return .press(t) }
        case .previous:
            if let t = find("previous") { return .press(t) }
        }
        return .notFound
    }

    /// 菜单里现在是「暂停」= 正在播
    static func neteaseIsPlaying(_ titles: [String]) -> Bool {
        let pause = (neteaseTable["pause"] ?? []).map(SystemText.normalize)
        return titles.contains { pause.contains(SystemText.normalize($0)) }
    }
}
