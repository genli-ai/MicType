import Foundation

/// 操作模式说话期间先把正在放的音乐停一下（用户 2026-12-15 要求：音乐和他的声音一起进麦克风，
/// 而且蓝牙耳机录音时音乐本来就被压成通话音质）。run 结束后按 `decide` 决定要不要接着放。
///
/// 全部在一条串行后台队列上做：暂停不会推迟开录；「恢复」一定排在「暂停」之后，哪怕用户一按就松。
final class MusicPause {
    static let shared = MusicPause(actions: SystemActions.shared)

    /// 一次操作里真正执行过的一步，带着执行那一刻前台界面属于哪个 App（系统动作为 nil）
    struct Executed: Equatable {
        var action: DesktopAction
        var frontBundleID: String?
    }

    enum Decision: Equatable {
        case resume
        /// 这次操作自己动了播放（播放 / 暂停 / 切换 / 点歌），或者在播放器窗口里点过东西：保持它留下的样子
        case leave
    }

    /// 纯函数（单测钉住）
    static func decide(executed: [Executed], playerBundleID: String) -> Decision {
        let player = playerBundleID.lowercased()
        for step in executed {
            switch step.action {
            case .media(let command, _):
                // 下一首 / 上一首不决定「放还是停」：暂停是我们加的，照样接着放
                if command == .play || command == .pause || command == .toggle { return .leave }
            case .playSong:
                return .leave
            default:
                if SafetyPolicy.isUIAction(step.action), step.frontBundleID?.lowercased() == player {
                    return .leave
                }
            }
        }
        return .resume
    }

    private let actions: SystemActions
    private let queue = DispatchQueue(label: "mictype.music-pause", qos: .userInitiated)
    private let lock = NSLock()
    /// 我们停掉的那个播放器（nil = 这次没停任何东西）
    private var held: SystemMediaPlan.Player?

    init(actions: SystemActions) {
        self.actions = actions
    }

    /// 这个播放器现在是不是被我们按着暂停（SystemActions 的「下一首」确认要知道：没出声是我们停的，不是它没在放）
    func isHolding(_ bundleID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return held?.bundleID.lowercased() == bundleID.lowercased()
    }

    /// 操作模式开录时调（主线程，立刻返回）
    func pauseIfPlaying() {
        queue.async {
            let running = Set(self.actions.effects.runningBundleIDs().map { $0.lowercased() })
            for player in SystemMediaPlan.Player.allCases where running.contains(player.bundleID.lowercased()) {
                guard self.actions.effects.isOutputtingAudio(bundleID: player.bundleID) == true else { continue }
                let outcome = self.actions.run(.media(.pause, app: player.rawValue))
                guard case .done = outcome else {
                    Log.info("MusicPause pause failed player=\(player.rawValue)")
                    return
                }
                self.lock.lock(); self.held = player; self.lock.unlock()
                Log.info("MusicPause paused player=\(player.rawValue)")
                return
            }
        }
    }

    /// 这一轮操作结束（含 Esc、没听到、识别失败）时调。可重复调：只有第一次有事做
    func release(executed: [Executed]) {
        queue.async {
            self.lock.lock()
            let player = self.held
            self.held = nil
            self.lock.unlock()
            guard let player else { return }
            let decision = Self.decide(executed: executed, playerBundleID: player.bundleID)
            Log.info("MusicPause release player=\(player.rawValue) decision=\(decision)")
            if decision == .resume {
                _ = self.actions.run(.media(.play, app: player.rawValue))
            }
        }
    }
}
