import Foundation

/// 执行「系统动作」：不需要读别的 App 界面的那些（开 App、开网址 / 文件 / 设置页、摆窗口、
/// 切声音输出、播放控制、建备忘录 / 提醒 / 日程、转交 Claude）。
/// 界面动作（menu / shortcut / press / setValue）和 say 不归这里，handles 返回 false。
///
/// 产品规矩：永远不替用户做「最后一步」——不发送、不提交、不付款、不删除。
/// 这里能做的只有「新建」（用户明说要建）和「打开 / 切换」，没有一处会发送、删除或覆盖已有内容。
final class SystemActions {

    static let shared = SystemActions(effects: SystemLiveEffects())

    static func handles(_ action: DesktopAction) -> Bool {
        switch action {
        case .openApp, .openURL, .openPath, .openSettings, .window, .audioOutput, .media, .playSong,
             .note, .reminder, .calendarEvent, .handoffToClaude:
            return true
        case .menu, .shortcut, .press, .setValue, .say, .clickAt, .typeText:
            return false
        }
    }

    /// completion 在主线程回调
    static func perform(_ action: DesktopAction, completion: @escaping (ActionOutcome) -> Void) {
        shared.perform(action, completion: completion)
    }

    let effects: SystemEffects
    private let queue = DispatchQueue(label: "mictype.system-actions", qos: .userInitiated)

    init(effects: SystemEffects) {
        self.effects = effects
    }

    func perform(_ action: DesktopAction, completion: @escaping (ActionOutcome) -> Void) {
        guard Self.handles(action) else {
            DispatchQueue.main.async { completion(.refused(tr("这一步不归系统动作处理", "Not a system action"))) }
            return
        }
        // 全部放后台：AppleScript / Spotlight / EventKit 授权弹窗都可能等上好几秒，不能卡住界面
        queue.async {
            let outcome = self.run(action)
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    // MARK: - 同步执行（单测用假 effects 直接调它）

    func run(_ action: DesktopAction) -> ActionOutcome {
        var detail = ""
        let outcome: ActionOutcome
        switch action {
        case .openApp(let name): outcome = openApp(name)
        case .openURL(let s): outcome = openURL(s)
        case .openPath(let q): outcome = openPath(q)
        case .openSettings(let pane): outcome = openSettings(pane)
        case .window(let placement): outcome = placeWindow(placement)
        case .audioOutput(let name): outcome = switchOutput(name)
        case .media(let command, let app): (outcome, detail) = media(command, app: app)
        case .playSong(let query): (outcome, detail) = playSong(query)
        case .note(let title, let body): (outcome, detail) = note(title: title, body: body)
        case .reminder(let title, let due): outcome = reminder(title: title, due: due)
        case .calendarEvent(let title, let start, let end): outcome = event(title: title, start: start, end: end)
        case .handoffToClaude(let prompt): outcome = handoff(prompt)
        case .menu, .shortcut, .press, .setValue, .say, .clickAt, .typeText:
            outcome = .refused(tr("这一步不归系统动作处理", "Not a system action"))
        }
        // 只记动作种类和结果，不记任何用户内容（名字、路径、歌名、正文）
        Log.info("DesktopSystem action=\(Self.kind(action)) result=\(Self.kind(outcome))\(detail)")
        return outcome
    }

    static func kind(_ action: DesktopAction) -> String {
        switch action {
        case .openApp: return "openApp"
        case .openURL: return "openURL"
        case .openPath: return "openPath"
        case .openSettings: return "openSettings"
        case .window(let p): return "window.\(p.rawValue)"
        case .audioOutput: return "audioOutput"
        case .media(let c, _): return "media.\(c.rawValue)"
        case .playSong: return "playSong"
        case .note: return "note"
        case .reminder: return "reminder"
        case .calendarEvent: return "calendarEvent"
        case .handoffToClaude: return "handoffToClaude"
        case .menu: return "menu"
        case .shortcut: return "shortcut"
        case .press: return "press"
        case .setValue: return "setValue"
        case .say: return "say"
        case .clickAt: return "clickAt"
        case .typeText: return "typeText"
        }
    }

    static func kind(_ outcome: ActionOutcome) -> String {
        switch outcome {
        case .done: return "done"
        case .stoppedBeforeFinalStep: return "stoppedBeforeFinalStep"
        case .refused: return "refused"
        case .failed: return "failed"
        }
    }

    // MARK: - 开 App

    private func openApp(_ name: String) -> ActionOutcome {
        let shown = SystemText.clip(name.trimmingCharacters(in: .whitespacesAndNewlines), 12)
        switch SystemAppResolver.resolve(name, in: effects.appCatalog()) {
        case .found(let app):
            let appName = SystemText.clip(SystemAppResolver.displayName(app), 16)
            return effects.openApplication(at: app.url)
                ? .done(tr("已打开\(appName)", "Opened \(appName)"))
                : .failed(tr("\(appName)打不开", "Couldn't open \(appName)"))
        case .ambiguous(let names):
            let list = names.prefix(3).map { SystemText.clip($0, 10) }.joined(separator: tr("、", ", "))
            return .failed(tr("有几个都像：\(list)", "Several apps match: \(list)"))
        case .notFound:
            return .failed(tr("没找到「\(shown)」", "No app named “\(shown)”"))
        }
    }

    // MARK: - 开网址

    private func openURL(_ raw: String) -> ActionOutcome {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return .refused(tr("只能打开 http / https 网址", "Only http/https links can be opened"))
        }
        let shown = SystemText.clip(host, 24)
        return effects.openURL(url)
            ? .done(tr("已打开 \(shown)", "Opened \(shown)"))
            : .failed(tr("网址没打开", "Couldn't open the link"))
    }

    // MARK: - 开文件 / 文件夹

    private func openPath(_ query: String) -> ActionOutcome {
        let home = effects.homeDirectory
        switch SystemPathQuery.classify(query, home: home) {
        case .path(let path):
            guard let info = effects.fileInfo(atPath: path) else {
                return .failed(tr("找不到这个路径", "That path doesn't exist"))
            }
            if let refusal = SystemPathQuery.refusal(path: path, info: info) { return refusalOutcome(refusal) }
            return open(path: path)
        case .folder(let folder):
            let url = folder.url(home: home)
            return effects.openURL(url)
                ? .done(tr("已打开\(Self.folderName(folder))", "Opened \(Self.folderName(folder))"))
                : .failed(tr("文件夹没打开", "Couldn't open the folder"))
        case .search(let spec):
            let scope = spec.scope?.url(home: home) ?? home
            let q = SystemPathQuery.spotlightQuery(spec, now: effects.now)
            guard let hits = effects.spotlight(query: q, scope: scope) else {
                return .failed(tr("Spotlight 搜索失败", "Spotlight search failed"))
            }
            // 先按扩展名筛掉脚本 / 安装包，再从最新的往下找第一个能开的
            let sorted = hits
                .filter { SystemPathQuery.refusal(path: $0.path, info: nil) == nil }
                .sorted { $0.date > $1.date }
            for hit in sorted.prefix(20) {
                guard let info = effects.fileInfo(atPath: hit.path),
                      SystemPathQuery.refusal(path: hit.path, info: info) == nil else { continue }
                return open(path: hit.path)
            }
            return .failed(tr("没找到符合描述的文件", "No file matches that description"))
        case .tooVague:
            return .failed(tr("说具体点：文件名或类型", "Say the file name or type"))
        }
    }

    private func open(path: String) -> ActionOutcome {
        let name = SystemText.clip((path as NSString).lastPathComponent, 18)
        return effects.openURL(URL(fileURLWithPath: path))
            ? .done(tr("已打开 \(name)", "Opened \(name)"))
            : .failed(tr("没打开 \(name)", "Couldn't open \(name)"))
    }

    private func refusalOutcome(_ refusal: SystemPathQuery.Refusal) -> ActionOutcome {
        switch refusal {
        case .isApp: return .refused(tr("这是应用，请说「打开某应用」", "That's an app — ask to open the app"))
        case .runnable: return .refused(tr("不打开脚本、安装包和程序", "Won't open scripts, installers or programs"))
        }
    }

    static func folderName(_ folder: SystemPathQuery.KnownFolder) -> String {
        switch folder {
        case .downloads: return tr("下载", "Downloads")
        case .desktop: return tr("桌面", "Desktop")
        case .documents: return tr("文稿", "Documents")
        case .applications: return tr("应用程序", "Applications")
        case .pictures: return tr("图片", "Pictures")
        case .movies: return tr("影片", "Movies")
        case .music: return tr("音乐", "Music")
        case .home: return tr("个人文件夹", "Home")
        }
    }

    // MARK: - 系统设置

    static let systemSettingsAppURL = URL(fileURLWithPath: "/System/Applications/System Settings.app")

    /// pane 是空的或就是「系统设置 / 设置 / System Settings / Preferences」这类整个 App 的名字
    static func namesSettingsItself(_ pane: String) -> Bool {
        let n = SystemText.normalize(pane)
        return n.isEmpty || settingsItselfNames.contains(n)
    }

    /// 词表（不是界面文字）：多行字面量，按行归一化
    private static let settingsItselfNames: Set<String> = Set("""
        System Settings
        Settings
        System Preferences
        Preferences
        系统设置
        设置
        系统偏好设置
        """.split(separator: "\n").map { SystemText.normalize(String($0)) })

    private func openSettings(_ pane: String) -> ActionOutcome {
        if let p = SystemSettingsPanes.lookup(pane) {
            let shown = SystemText.clip(pane.trimmingCharacters(in: .whitespacesAndNewlines), 10)
            return effects.openURL(p.url)
                ? .done(tr("已打开设置：\(shown)", "Opened Settings: \(shown)"))
                : .failed(tr("设置页没打开", "Couldn't open that settings pane"))
        }
        // 说的就是「系统设置」本身（2026-12-15 真机：模型给了 pane "System Settings"）：打开首页，不算没认出
        if Self.namesSettingsItself(pane) {
            return effects.openApplication(at: Self.systemSettingsAppURL)
                ? .done(tr("已打开系统设置", "Opened System Settings"))
                : .failed(tr("系统设置没打开", "Couldn't open System Settings"))
        }
        // 不认识的页：打开设置首页，并说清楚没找到那一页
        return effects.openApplication(at: Self.systemSettingsAppURL)
            ? .done(tr("没认出这一页，已打开系统设置", "Unknown pane — opened System Settings"))
            : .failed(tr("系统设置没打开", "Couldn't open System Settings"))
    }

    // MARK: - 窗口

    private func placeWindow(_ placement: WindowPlacement) -> ActionOutcome {
        switch effects.focusedWindow() {
        case .noPermission:
            return .failed(tr("需要辅助功能权限", "Needs Accessibility permission"))
        case .ownApp:
            return .refused(tr("不移动 MicType 自己的窗口", "Won't move MicType's own window"))
        case .noWindow:
            return .failed(tr("前台应用没有窗口", "The front app has no window"))
        case .fullScreen:
            return .failed(tr("窗口在全屏中，先退出全屏", "Window is full screen — exit it first"))
        case .window(let frame, let token):
            switch SystemWindowLayout.target(placement, windowAX: frame, screens: effects.screens()) {
            case .failure(.singleScreen):
                return .failed(tr("只有一块屏幕", "There's only one display"))
            case .failure(.noScreens):
                return .failed(tr("读不到屏幕信息", "Couldn't read the displays"))
            case .success(let target):
                guard effects.setWindowFrame(target, token: token) else {
                    return .failed(tr("这个窗口不让移动", "This window can't be moved"))
                }
                return .done(Self.windowMessage(placement))
            }
        }
    }

    static func windowMessage(_ placement: WindowPlacement) -> String {
        switch placement {
        case .leftHalf: return tr("已放到左半边", "Moved to the left half")
        case .rightHalf: return tr("已放到右半边", "Moved to the right half")
        case .maximize: return tr("已铺满屏幕", "Filled the screen")
        case .center: return tr("已居中", "Centered")
        case .nextScreen: return tr("已移到另一块屏幕", "Moved to the next display")
        }
    }

    // MARK: - 声音输出

    private func switchOutput(_ name: String) -> ActionOutcome {
        let devices = effects.outputDevices()
        guard !devices.isEmpty else { return .failed(tr("没读到声音输出设备", "No audio output devices found")) }
        switch SystemAudioMatcher.match(name, devices: devices) {
        case .found(let device):
            let shown = SystemText.clip(device.name, 16)
            if effects.defaultOutputDeviceID() == device.id {
                return .done(tr("已经在用 \(shown)", "Already using \(shown)"))
            }
            return effects.setDefaultOutputDevice(device.id)
                ? .done(tr("已切到 \(shown)", "Switched to \(shown)"))
                : .failed(tr("声音输出没切过去", "Couldn't switch the output"))
        case .ambiguous:
            return .failed(tr("有几个设备都像，请说全名", "Several devices match — say the full name"))
        case .notFound:
            // 不列设备名：没匹配上时不往外报用户的设备清单
            return .failed(tr("没找到这个输出设备", "No matching output device"))
        }
    }

    // MARK: - 播放控制

    private func media(_ command: MediaCommand, app: String?) -> (ActionOutcome, String) {
        let running = effects.runningBundleIDs()
        var playing: Set<SystemMediaPlan.Player>?
        if SystemMediaPlan.needsPlayingState(explicit: app, running: running) {
            playing = currentlyPlaying(running: running)
        }
        switch SystemMediaPlan.choose(explicit: app, running: running,
                                      frontmost: effects.frontmostBundleID(), playing: playing) {
        case .unknownPlayer:
            return (.failed(tr("不认识这个播放器", "Unknown music player")), "")
        case .noneRunning:
            return (.failed(tr("没有在运行的播放器", "No music player is running")), "")
        case .player(let player):
            let detail = " player=\(player.rawValue)"
            switch player.strategy {
            case .appleScript:
                let script = SystemScriptText.mediaCommand(bundleID: player.bundleID,
                                                           verb: SystemMediaPlan.appleScriptVerb(command))
                let result = effects.runAppleScript(script, timeout: 10)
                if case .ok = result {
                    // 「播放」要确认真的在放：脚本没报错不等于有歌可放（空队列 / 没选歌）
                    if command == .play,
                       case .ok(let state) = effects.runAppleScript(SystemScriptText.playerState(bundleID: player.bundleID),
                                                                    timeout: 4),
                       let state, state.lowercased() != "playing" {
                        return (.failed(Self.notPlaying(player)), detail + " verify=notPlaying")
                    }
                    return (.done(Self.mediaMessage(command, player)), detail)
                }
                return (Self.scriptFailure(result, app: player.displayName), detail + Self.codeDetail(result))
            case .menuPress:
                let (outcome, extra) = pressNetEase(command, player: player, running: running)
                return (outcome, detail + extra)
            }
        }
    }

    private func currentlyPlaying(running: [String]) -> Set<SystemMediaPlan.Player> {
        var out = Set<SystemMediaPlan.Player>()
        for player in SystemMediaPlan.Player.allCases
        where running.contains(where: { $0.lowercased() == player.bundleID.lowercased() }) {
            switch player.strategy {
            case .appleScript:
                if case .ok(let state) = effects.runAppleScript(SystemScriptText.playerState(bundleID: player.bundleID),
                                                                timeout: 4),
                   state?.lowercased() == "playing" {
                    out.insert(player)
                }
            case .menuPress:
                if let titles = effects.menuItemTitles(bundleID: player.bundleID,
                                                       menuTitles: SystemMediaPlan.neteaseMenuTitles),
                   SystemMediaPlan.neteaseIsPlaying(titles) {
                    out.insert(player)
                }
            }
        }
        return out
    }

    /// 等 App 就绪（菜单栏读得到）最多多久。刚 openApp 的冷启动 / 从最小化回来，菜单栏可能还没出来
    static let menuReadyWait: TimeInterval = 3
    /// 按了播放之后等「真的出声」最多多久（实测网易云约 0.1 s）
    static let audioConfirmWait: TimeInterval = 1.5
    /// 按了暂停之后等菜单那一项变回「播放」最多多久（出声信号暂停后要好几秒才落，不能拿它确认暂停）
    static let menuConfirmWait: TimeInterval = 1.0
    static let pollStep: TimeInterval = 0.1

    /// 返回 (结果, 日志细节)。日志细节只有分支与确认方式，不含内容。
    /// 2026-12-15 的教训：以前「AXPress 成功」或「菜单上写着暂停」就报「开始播放」——
    /// 用户那边报了成功却没出声。现在播放一律要看到这个 App 真的在出声才算数，看不到就照实说
    private func pressNetEase(_ command: MediaCommand, player: SystemMediaPlan.Player,
                              running: [String]) -> (ActionOutcome, String) {
        let name = player.displayName
        let menus = SystemMediaPlan.neteaseMenuTitles
        let isRunning = running.contains(where: { $0.lowercased() == player.bundleID.lowercased() })
            || effects.runningBundleIDs().contains(where: { $0.lowercased() == player.bundleID.lowercased() })
        guard isRunning else {
            return (.failed(tr("请先打开\(name)", "Open \(name) first")), "")
        }
        // 就绪：菜单栏读得到为止（刚打开 / 刚从最小化回来）
        var waited: TimeInterval = 0
        var titles = effects.menuItemTitles(bundleID: player.bundleID, menuTitles: menus)
        while titles == nil, waited + 1e-6 < Self.menuReadyWait {
            effects.sleep(Self.pollStep)
            waited += Self.pollStep
            titles = effects.menuItemTitles(bundleID: player.bundleID, menuTitles: menus)
        }
        let ready = waited > 0 ? " readyWaitMs=\(Int(waited * 1000))" : ""
        guard let titles else {
            return (.failed(tr("读不到\(name)的菜单", "Couldn't read \(name)'s menu")), ready)
        }
        switch SystemMediaPlan.neteaseDecision(command, available: titles) {
        case .alreadyDone:
            if command == .pause {
                return (.done(tr("\(name)已经暂停", "\(name) is already paused")), ready + " branch=already")
            }
            // 菜单写着「暂停」不等于在出声（卡住 / 菜单没刷新）：看一眼声音
            switch effects.isOutputtingAudio(bundleID: player.bundleID) {
            case false?:
                return (.failed(tr("\(name)显示在播放，但没有出声", "\(name) says it's playing, but there's no sound")),
                        ready + " branch=already verify=silent")
            case true?:
                return (.done(tr("\(name)已经在播放", "\(name) is already playing")), ready + " branch=already verify=audio")
            case nil:
                return (.done(tr("\(name)已经在播放", "\(name) is already playing")), ready + " branch=already verify=unknown")
            }
        case .notFound:
            return (.failed(tr("\(name)菜单里没有这一项", "\(name) has no such menu item")), ready)
        case .press(let title):
            switch effects.pressMenuItem(bundleID: player.bundleID, menuTitles: menus, itemTitle: title) {
            case .pressed: break
            case .appNotRunning: return (.failed(tr("请先打开\(name)", "Open \(name) first")), ready)
            case .noPermission: return (.failed(tr("需要辅助功能权限", "Needs Accessibility permission")), ready)
            case .itemNotFound: return (.failed(tr("\(name)菜单里没有这一项", "\(name) has no such menu item")), ready)
            }
            return confirm(command, player: player, detail: ready + " branch=pressed")
        }
    }

    /// 按下之后确认结果
    private func confirm(_ command: MediaCommand, player: SystemMediaPlan.Player,
                         detail: String) -> (ActionOutcome, String) {
        let name = player.displayName
        switch command {
        case .play, .next, .previous:
            // 下一首 / 上一首时播放器是操作模式开录时我们自己停的：等不到声音是应该的，这一轮结束会接着放
            if command != .play, MusicPause.shared.isHolding(player.bundleID) {
                return (.done(Self.mediaMessage(command, player)), detail + " verify=heldByOperate")
            }
            let t0 = effects.now
            let heard = waitForAudio(bundleID: player.bundleID)
            let ms = " verifyMs=\(Int(effects.now.timeIntervalSince(t0) * 1000))"
            switch heard {
            case true?:
                return (.done(Self.mediaMessage(command, player)), detail + " verify=audio" + ms)
            case false?:
                if command == .play {
                    return (.failed(Self.notPlaying(player)), detail + " verify=silent" + ms)
                }
                // 切了歌，但播放器停着：照实说
                return (.done(tr("\(name)：已切歌，但没有在播放", "\(name): skipped, but nothing is playing")),
                        detail + " verify=silent" + ms)
            case nil:
                if command == .play {
                    return (.done(tr("已按\(name)的播放，没法确认是否出声", "Pressed play in \(name); couldn't confirm sound")),
                            detail + " verify=unknown")
                }
                return (.done(Self.mediaMessage(command, player)), detail + " verify=unknown")
            }
        case .pause:
            // 出声信号暂停后要好几秒才落：看菜单那一项是不是变回了「播放」
            var waited: TimeInterval = 0
            while true {
                if let titles = effects.menuItemTitles(bundleID: player.bundleID,
                                                       menuTitles: SystemMediaPlan.neteaseMenuTitles),
                   !SystemMediaPlan.neteaseIsPlaying(titles) {
                    return (.done(Self.mediaMessage(command, player)), detail + " verify=menu")
                }
                if waited + 1e-6 >= Self.menuConfirmWait { break }
                effects.sleep(Self.pollStep)
                waited += Self.pollStep
            }
            return (.failed(tr("没能确认\(name)已暂停", "Couldn't confirm \(name) paused")), detail + " verify=menuUnchanged")
        case .toggle:
            return (.done(Self.mediaMessage(command, player)), detail)
        }
    }

    /// true = 出声了；false = 等满也没出声；nil = 读不到出声信号
    private func waitForAudio(bundleID: String) -> Bool? {
        var waited: TimeInterval = 0
        while true {
            guard let on = effects.isOutputtingAudio(bundleID: bundleID) else { return nil }
            if on { return true }
            if waited + 1e-6 >= Self.audioConfirmWait { return false }
            effects.sleep(Self.pollStep)
            waited += Self.pollStep
        }
    }

    static func notPlaying(_ player: SystemMediaPlan.Player) -> String {
        let name = player.displayName
        return tr("按了\(name)的播放，但没有出声", "Pressed play in \(name), but no sound came out")
    }

    static func mediaMessage(_ command: MediaCommand, _ player: SystemMediaPlan.Player) -> String {
        let name = player.displayName
        switch command {
        case .play: return tr("\(name)：开始播放", "\(name): playing")
        case .pause: return tr("\(name)：已暂停", "\(name): paused")
        case .toggle: return tr("\(name)：已切换播放", "\(name): play/pause toggled")
        case .next: return tr("\(name)：下一首", "\(name): next track")
        case .previous: return tr("\(name)：上一首", "\(name): previous track")
        }
    }

    // MARK: - 点歌

    private func playSong(_ query: String) -> (ActionOutcome, String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return (.failed(tr("没听清要放哪首", "Which song?")), "") }
        let result = effects.runAppleScript(SystemScriptText.playSong(query: q), timeout: 20)
        switch result {
        case .ok(let name?) where !name.isEmpty:
            return (.done(tr("正在播放：\(SystemText.clip(name, 14))", "Playing: \(SystemText.clip(name, 30))")), "")
        case .ok:
            // 只搜本机资料库：Apple Music 曲库没有脚本接口
            return (.failed(tr("资料库里没有（只搜本机资料库）", "Not in your Music library (local only)")), "")
        default:
            return (Self.scriptFailure(result, app: tr("音乐", "Music")), Self.codeDetail(result))
        }
    }

    // MARK: - 备忘录

    private func note(title: String?, body: String) -> (ActionOutcome, String) {
        let hasTitle = !(title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasTitle || !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (.failed(tr("备忘录内容是空的", "The note is empty")), "")
        }
        let result = effects.runAppleScript(SystemScriptText.newNote(title: title, body: body), timeout: 20)
        if case .ok = result { return (.done(tr("已新建备忘录", "Note created")), "") }
        return (Self.scriptFailure(result, app: tr("备忘录", "Notes")), Self.codeDetail(result))
    }

    // MARK: - 提醒事项 / 日程

    private func reminder(title: String, due: String?) -> ActionOutcome {
        switch SystemEventPlanning.reminder(title: title, due: due) {
        case .failure(let f): return Self.planFailure(f)
        case .success(let plan):
            switch effects.saveReminder(plan) {
            case .saved: return .done(tr("已添加提醒", "Reminder added"))
            case .denied: return .failed(tr("请在隐私设置里允许访问提醒事项", "Allow Reminders in Privacy & Security"))
            case .noDefaultList: return .failed(tr("没有默认的提醒列表", "No default reminders list"))
            case .failed: return .failed(tr("提醒没存上", "Couldn't save the reminder"))
            }
        }
    }

    private func event(title: String, start: String, end: String?) -> ActionOutcome {
        switch SystemEventPlanning.event(title: title, start: start, end: end) {
        case .failure(let f): return Self.planFailure(f)
        case .success(let plan):
            switch effects.saveEvent(plan) {
            case .saved: return .done(tr("已添加日程", "Event added"))
            case .denied: return .failed(tr("请在隐私设置里允许访问日历", "Allow Calendars in Privacy & Security"))
            case .noDefaultList: return .failed(tr("没有默认日历", "No default calendar"))
            case .failed: return .failed(tr("日程没存上", "Couldn't save the event"))
            }
        }
    }

    private static func planFailure(_ f: SystemEventPlanning.Failure) -> ActionOutcome {
        switch f {
        case .emptyTitle: return .failed(tr("标题是空的", "The title is empty"))
        case .badDate: return .failed(tr("没听懂日期时间", "Couldn't understand the date"))
        case .endBeforeStart: return .failed(tr("结束时间早于开始", "The end is before the start"))
        }
    }

    // MARK: - 转交 Claude

    private func handoff(_ prompt: String) -> ActionOutcome {
        guard let links = SystemClaudeLink.links(prompt: prompt) else {
            return .failed(tr("没有要交给 Claude 的内容", "Nothing to hand to Claude"))
        }
        // 装了 Claude 桌面版就用 claude://，没装退到网页版
        let useApp = effects.hasHandler(for: links.app)
        guard effects.openURL(useApp ? links.app : links.web) else {
            return .failed(tr("Claude 没打开", "Couldn't open Claude"))
        }
        if links.truncated { return .done(tr("已在 Claude 预填（过长已截断）", "Prefilled in Claude (truncated)")) }
        return useApp
            ? .done(tr("已在 Claude 预填，未发送", "Prefilled in Claude — not sent"))
            : .done(tr("已在网页版 Claude 预填，未发送", "Prefilled on claude.ai — not sent"))
    }

    // MARK: - AppleScript 失败

    static func scriptFailure(_ result: SystemScriptResult, app: String) -> ActionOutcome {
        switch result {
        case .ok:
            return .done("")
        case .busy:
            return .failed(tr("上一个操作还在等待", "Still waiting on the previous request"))
        case .timedOut:
            return .failed(tr("\(app)没有响应", "\(app) didn't respond"))
        case .error(let code):
            switch SystemScriptText.failure(forCode: code) {
            case .notAuthorized:
                return .failed(tr("请在隐私设置 › 自动化里允许 MicType", "Allow MicType in Privacy & Security › Automation"))
            case .appNotRunning:
                return .failed(tr("\(app)没有在运行", "\(app) isn't running"))
            case .timedOut:
                return .failed(tr("\(app)没有响应", "\(app) didn't respond"))
            case .other:
                return .failed(tr("\(app)没执行成功", "\(app) couldn't do that"))
            }
        }
    }

    /// 日志里带上脚本错误码（不含任何用户内容），远程排查 -1743 之类靠它
    static func codeDetail(_ result: SystemScriptResult) -> String {
        switch result {
        case .error(let code): return " code=\(code)"
        case .timedOut: return " timeout"
        case .busy: return " busy"
        case .ok: return ""
        }
    }
}
