import AppKit

/// 操作模式（按住左 Option）的落点：把一句口头指令变成桌面上的动作。
///
/// 一次操作 = 一个 `DesktopAgent.Run`，内部最多 `maxRounds` 轮「看 → 想 → 做」：
///   开录那一刻 `begin(target:)` → 在后台读前台 App 的界面（与用户说话并行，不加等待）；
///   识别完 `handle(instruction:)` → 等界面读完（最多 captureWait）→ 规划 → 安全校验 →
///   只执行 `actions[0..<executableCount]`，一步一步来，任一步不是 `.done` 就停；
///   模型说 `done=false`（「做完给我看新屏幕」）→ 等界面稳定（ScreenSettle）→ 读**当前前台**
///   （永远不读 MicType 自己）→ 带着原话 + 已执行记录再规划一轮。每轮都重新过 SafetyPolicy，
///   ref 只在产生它的那一轮有效（新快照一建，旧会话作废）。
///
/// 上限：`maxRounds` 轮、整次 `maxRunSeconds` 秒（从识别完算起）。模型 done=false 却不给新动作、
/// 或者原样重复上一轮的计划，都当成「卡住了」收掉，绝不空转。
///
/// 取消：`cancel()`（Esc）——任何阶段都生效：规划中掐断请求，执行中不再开始下一步，
/// 等界面稳定时不再读；之后**不回调**。
/// 打断：`interrupt()`（用户自己动了键盘 / 鼠标）——第一轮规划期间不理（那时 App 还没动过手）；
/// 执行中 = 不再开始下一步；等界面稳定 / 后面几轮规划中 = 当场停（App 正在操作途中，用户接手了）。
///
/// 日志只记动作种类、结果种类、毫秒数、元素个数：绝不记指令原文、屏幕文字、标签或输入框内容。
enum DesktopAgent {

    /// 一次操作最多几轮「看 → 想 → 做」
    static let maxRounds = 6
    /// 一次操作的总时长上限（秒，从识别完算起）。到点不再开新一轮
    static let maxRunSeconds: TimeInterval = 30
    /// 后面几轮的规划至少要留这么多秒，不够就不开这一轮（开了也只会超时）
    static let minPlanSeconds: TimeInterval = 3

    /// 一次操作的结果。outcome 的文字就是悬浮窗上那一句（已本地化）
    struct Report: Equatable {
        var outcome: ActionOutcome
        /// 真正执行过的步数（所有轮加起来，含 .say）
        var executed: Int
        /// 结果文字来自模型的 .say（不是 App 自己的回执）：悬浮窗按中性提示显示
        var spoken: Bool = false
        /// 用了几轮规划
        var rounds: Int = 1
    }

    /// 读到的前台界面 + 在这份界面上执行界面动作的入口
    struct Screen {
        var snapshot: UISnapshot
        /// 界面动作与截图动作都从这里执行（截图动作只在 image 非空时会出现：安全规则把关）
        var perform: (DesktopAction, @escaping (ActionOutcome) -> Void) -> Void
        /// 窗口读不到时的那张截图（VisionPolicy 说该截、且截到了）
        var image: VisionImage? = nil
        /// 该截图却没有屏幕录制权限
        var visionBlocked = false
    }

    /// 一轮规划的输入
    struct PlanInput {
        var utterance: String
        var snapshot: UISnapshot?
        /// 前面几轮已经执行过的步骤（第一轮为空）
        var history: [PlanStep]
        var image: VisionImage?
        var timeout: TimeInterval
        /// 正在运行的 App、装了哪些播放器（解析被识别错的 App 名）
        var apps: PlanAppContext? = nil
        /// App 自己查到的事实（放在已执行记录后面），如「播放器还没出声」
        var notes: [String] = []
    }

    /// 悬浮窗「想」形态下那行小字要说的进度
    enum Progress: Equatable {
        case planning(round: Int)
        case executing(step: Int)
        case looking(round: Int)
    }

    /// 外部依赖，全部可注入（单测用假的）。所有回调都必须回到主线程
    struct Dependencies {
        typealias Cancel = () -> Void
        /// 读界面。target 为 nil = 当前前台。读不到（没权限 / 前台是自己 …）回 nil：系统动作照样能做
        var capture: (NSRunningApplication?, @escaping (Screen?) -> Void) -> Void
        /// 规划。返回的闭包 = 取消这次请求（取消后不回调）
        var plan: (PlanInput, @escaping (Result<DesktopPlan, DesktopPlanner.PlannerError>) -> Void) -> Cancel
        /// 安全校验：(计划, 这一轮的界面, 这一轮有没有附截图)
        var evaluate: (DesktopPlan, UISnapshot?, SafetyContext) -> SafetyOutcome
        var system: (DesktopAction, @escaping (ActionOutcome) -> Void) -> Void
        /// 延时（等界面读完的兜底超时、等界面稳定）
        var after: (TimeInterval, @escaping () -> Void) -> Void
        /// 单调时钟（秒）
        var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        /// 识别完之后最多再等第一份界面多久。正常情况下界面在用户说话期间早就读完了
        var captureWait: TimeInterval = 1.5
        /// 一次操作结束（含 Esc）时的排查记录：live 写进听写历史（受「保存听写历史」开关管）
        var record: (OperateTrace) -> Void = { _ in }
        /// 每轮规划前取一次：正在运行的 App 与播放器（主线程）
        var appContext: () -> PlanAppContext? = { nil }
        /// 这个播放器在不在出声：最多等 playbackWait 秒，一出声就回 true；读不到回 nil（主线程回调）
        var audioPlaying: (String, @escaping (Bool?) -> Void) -> Void = { _, done in done(nil) }

        static var live: Dependencies {
            Dependencies(
                capture: { target, completion in
                    UISnapshotReader.shared.capture(target: target) { result in
                        switch result {
                        case .success(let session):
                            var screen = Screen(snapshot: session.snapshot, perform: { action, done in
                                UIActionExecutor.shared.execute(action, in: session) { done($0.outcome) }
                            })
                            // 窗口读不到（且不是聊天 / 终端 / 密码这类）：这一刻只截这一个窗口
                            guard VisionPolicy.shouldScreenshot(session.snapshot) else {
                                completion(screen)
                                return
                            }
                            VisionCapture.capture(pid: session.pid, bundleID: session.bundleID) { shot in
                                switch shot {
                                case .success(let image):
                                    screen.image = image
                                    screen.perform = { action, done in
                                        if VisionExecutor.handles(action) {
                                            VisionExecutor.shared.execute(action, image: image, completion: done)
                                        } else {
                                            UIActionExecutor.shared.execute(action, in: session) { done($0.outcome) }
                                        }
                                    }
                                case .failure(.noPermission):
                                    screen.visionBlocked = true
                                case .failure:
                                    break
                                }
                                completion(screen)
                            }
                        case .failure(let error):
                            Log.info("Operate screen unavailable reason=\(error.reason)")
                            completion(nil)
                        }
                    }
                },
                plan: { input, completion in
                    let handle = DesktopPlanner.plan(utterance: input.utterance, snapshot: input.snapshot,
                                                     history: input.history, image: input.image,
                                                     apps: input.apps, notes: input.notes,
                                                     timeout: input.timeout) { reply in
                        completion(reply.result)
                    }
                    return { handle.cancel() }
                },
                evaluate: { SafetyPolicy.evaluate($0, snapshot: $1, context: $2) },
                system: SystemActions.perform,
                after: { seconds, block in DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: block) },
                record: { HistoryStore.shared.recordOperate($0) },
                appContext: { DesktopAgent.liveAppContext() },
                audioPlaying: { bundleID, done in DesktopAgent.liveAudioPlaying(bundleID: bundleID, done: done) })
        }
    }

    /// 有窗口的 App（不含自己）的名字 + 三个已知播放器装了没有、开着没有。只读、主线程、很快
    static func liveAppContext() -> PlanAppContext {
        let me = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != me }
        let names = Array(Set(apps.compactMap(\.localizedName))).sorted().prefix(PlanAppContext.maxRunning)
        let runningIDs = Set(apps.compactMap { $0.bundleIdentifier?.lowercased() })
        let players = SystemMediaPlan.Player.allCases.compactMap { player -> PlanAppContext.Player? in
            let running = runningIDs.contains(player.bundleID.lowercased())
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: player.bundleID) else {
                return nil
            }
            let name = FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "")
            return PlanAppContext.Player(name: name, running: running)
        }
        return PlanAppContext(running: Array(names), players: players)
    }

    /// 播放器真出声了没有：每 playbackPoll 秒看一次，最多 playbackWait 秒。
    /// 2026-12-15 网易云实测：接着放暂停的那首 0.3 s 就出声，换一首新歌（要缓冲）3–4 s 才出声；
    /// 暂停后这个读数要 3–7 s 才变回 false，所以只拿它确认「开始了」
    static let playbackWait: TimeInterval = 6.0
    static let playbackPoll: TimeInterval = 0.25

    static func liveAudioPlaying(bundleID: String, done: @escaping (Bool?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let effects = SystemActions.shared.effects
            var last: Bool? = nil
            let deadline = Date().addingTimeInterval(playbackWait)
            repeat {
                last = effects.isOutputtingAudio(bundleID: bundleID)
                if last == true || last == nil { break }
                Thread.sleep(forTimeInterval: playbackPoll)
            } while Date() < deadline
            let result = last
            DispatchQueue.main.async { done(result) }
        }
    }

    /// 开一次：记下目标 App 并立刻开始读界面（在后台，与用户说话并行）
    static func begin(target: NSRunningApplication?, dependencies: Dependencies = .live) -> Run {
        let run = Run(dependencies: dependencies)
        run.startCapture(target: target)
        return run
    }

    // MARK: - 话术

    enum Copy {
        static var interrupted: String {
            tr("你动了键盘或鼠标，已停下", "Stopped because you used the keyboard or mouse.")
        }
        static var done: String { tr("已完成", "Done") }
        /// 前面几步做完了、停在最后一步：先说做了，再说为什么停
        static func stoppedAfterWork(_ reason: String) -> String {
            tr("已做好前面的步骤。\(reason)", "Done up to here. \(reason)")
        }
        static var roundLimit: String {
            tr("步骤较多，先做到这里，剩下的请再说一次", "That's as far as I go in one go. Say the rest again.")
        }
        static var timeLimit: String {
            tr("用时较长，先做到这里，剩下的请再说一次", "That took a while, so I stopped here. Say the rest again.")
        }
        /// 该看截图却没权限：在「做不成」的结果上换成这一句（告诉用户去哪开）
        static var visionBlocked: String { VisionCopy.noPermission }
        /// 要播放的请求，点完了播放器却没出声
        static var playbackNotStarted: String {
            tr("点了，但播放器没有出声", "I clicked, but the player isn't playing.")
        }
        /// 浏览器的树等到上限还没建好（浏览器不截图）：如实收手
        static var browserUnreadable: String {
            tr("浏览器页面还读不到，请稍后再说一次", "I can't read the browser page yet. Please try again.")
        }
        /// 要开的开关本来就开着（要关的本来就关着）：不按，如实说
        static func switchAlready(_ label: String, on: Bool) -> String {
            on ? tr("「\(label)」本来就是开着的，没动它", "\(label) is already on, so I left it.")
               : tr("「\(label)」本来就是关着的，没动它", "\(label) is already off, so I left it.")
        }
        static var stuck: String {
            tr("没能继续往下做，剩下的请你来", "I couldn't get any further. Please take it from here.")
        }

        /// 悬浮窗「想」形态的那行小字。第一轮规划不写（与平常的处理中一样安静）
        static func progress(_ progress: Progress) -> String? {
            switch progress {
            case .planning(let round):
                return round <= 1 ? nil : tr("想下一步…", "Planning the next step…")
            case .executing(let step):
                return tr("第 \(step) 步", "Step \(step)")
            case .looking:
                return tr("看一眼屏幕…", "Checking the screen…")
            }
        }
    }

    // MARK: - 一次操作

    final class Run {
        enum State: Equatable {
            case capturing, planning, executing, settling, finished, cancelled
        }

        private let deps: Dependencies
        private(set) var state: State = .capturing
        /// 第几轮（1 起）
        private(set) var round = 1
        /// 进度（主线程）。悬浮窗那行小字跟着它走
        var onProgress: ((Progress) -> Void)?

        private var captureDone = false
        private var screen: Screen?
        private var utterance = ""
        private var completion: ((Report) -> Void)?
        private var cancelPlan: Dependencies.Cancel?
        private var interrupted = false
        /// 识别完、交到这里的那一刻（总时长上限从这里算：录音期间不算）
        private var startedAt: TimeInterval = 0
        /// 开这一次的那一刻（按下热键时）。识别完之前就被取消时，日志按它算时长
        private let createdAt: TimeInterval
        /// 排查记录（只进听写历史，见 OperateTrace）
        private var traceLines: [String] = []
        private var history: [PlanStep] = []
        /// 真正执行过的步骤 + 当时前台界面的 App（MusicPause 决定要不要接着放音乐）
        private(set) var executedActions: [MusicPause.Executed] = []
        private var lastDone: String?
        private var lastSpoken = false
        private var previousActions: [DesktopAction]?
        /// 上一轮以「点搜索框 + 打字」收尾时那个 App 的 bundle（见 SafetyContext.searchTypedInBundle）
        private var searchTypedInBundle: String?
        /// 「开完再看一眼」这次用过了没有（每次操作至多一次）
        private var forcedFollowUp = false
        /// 有哪一轮的计划说了 expectsAudio（这句话要开始播放）
        private var playbackRequested = false
        /// 「播放器还没出声」多给过一轮没有（每次操作至多一次）
        private var settingsNudged = false
        private var playbackRetried = false
        /// App 自己查到的事实，带给下一轮规划
        private var notes: [String] = []
        /// 「界面变了」重新规划过没有（每次操作至多一次）
        private var staleReplanned = false
        /// 这次操作里有没有哪一轮「该截图却没权限」
        private var visionBlocked = false
        /// 每次进入新阶段 +1：挂着的延时回来时对不上就作废（取消 / 打断之后的残留定时器）
        private var epoch = 0

        init(dependencies: Dependencies) {
            self.deps = dependencies
            self.createdAt = dependencies.clock()
        }

        /// 正在执行动作（用户输入会打断的那一段）
        var isExecuting: Bool { state == .executing }

        fileprivate func startCapture(target: NSRunningApplication?) {
            let t0 = deps.clock()
            deps.capture(target) { [weak self] screen in
                guard let self = self, !self.captureDone else { return }
                self.captureDone = true
                self.screen = screen
                Log.info("Operate capture ready=\(screen != nil)"
                         + " elements=\(screen?.snapshot.elements.count ?? 0)"
                         + " ms=\(Int((self.deps.clock() - t0) * 1000))")
                self.proceedIfReady()
            }
        }

        /// 识别完：交给这一次。completion 在主线程、至多一次；cancel() 之后不再回调
        func handle(instruction: String, completion: @escaping (Report) -> Void) {
            guard state == .capturing, self.completion == nil else { return }
            startedAt = deps.clock()
            utterance = instruction
            self.completion = completion
            if !captureDone {
                deps.after(deps.captureWait) { [weak self] in
                    guard let self = self, !self.captureDone else { return }
                    // 界面读太久：不等了，按「没有界面」继续（系统动作照样能做）
                    Log.info("Operate capture timed out — planning without screen")
                    self.captureDone = true
                    self.proceedIfReady()
                }
            }
            proceedIfReady()
        }

        /// Esc：任何阶段都生效。之后不回调
        func cancel() {
            guard state != .finished, state != .cancelled else { return }
            let was = state
            state = .cancelled
            epoch += 1
            cancelPlan?()
            cancelPlan = nil
            completion = nil
            // 识别还没交过来（startedAt 没设）：按开这一次的时间算
            let ms = Int((deps.clock() - (utterance.isEmpty ? createdAt : startedAt)) * 1000)
            Log.info("Operate run cancelled during=\(was) round=\(round) ms=\(ms)")
            if !utterance.isEmpty {
                deps.record(OperateTrace(utterance: utterance, lines: traceLines, result: "cancelled"))
            }
        }

        /// 用户自己动了键盘 / 鼠标。第一轮规划之前（含）不理；执行中停在下一步之前；
        /// 等界面稳定 / 后面几轮规划中当场停
        func interrupt() {
            guard !interrupted else { return }
            switch state {
            case .executing:
                interrupted = true
                Log.info("Operate run interrupted by user input during=executing round=\(round)")
            case .settling:
                interrupted = true
                Log.info("Operate run interrupted by user input during=settling round=\(round)")
                epoch += 1
                finish(.stoppedBeforeFinalStep(Copy.interrupted))
            case .planning where round > 1:
                interrupted = true
                Log.info("Operate run interrupted by user input during=planning round=\(round)")
                cancelPlan?()
                cancelPlan = nil
                finish(.stoppedBeforeFinalStep(Copy.interrupted))
            default:
                break
            }
        }

        private var elapsed: TimeInterval { deps.clock() - startedAt }
        private var elapsedMs: Int { Int(elapsed * 1000) }

        private func proceedIfReady() {
            guard state == .capturing, captureDone, completion != nil else { return }
            planRound()
        }

        /// 这一轮执行完的最后一步是「打开」（App / 网址 / 文件夹）
        static func endsOnOpen(_ executed: [DesktopAction]) -> Bool {
            switch executed.last {
            case .openApp?, .openURL?, .openPath?: return true
            default: return false
            }
        }

        /// 这一轮真的执行完的最后一步是 typeText、且它前面那次点击的 label 像搜索框 → 记下 App
        static func searchTypingBundle(executed: [DesktopAction], plan: DesktopPlan,
                                       snapshot: UISnapshot?) -> String? {
            guard let snapshot = snapshot, case .typeText? = executed.last,
                  let label = SafetyPolicy.clickLabel(before: executed.count - 1, in: plan),
                  SafetyPolicy.isSearchLabel(label) else { return nil }
            return snapshot.bundleID
        }

        // MARK: 想

        private func planRound() {
            // 动过手之后看到的是读不到的浏览器（等到 browserCap 还没建好树）：浏览器不截图，没法往下做
            if round > 1, let snap = screen?.snapshot, snap.windowUnreadable, screen?.image == nil,
               SafetyLexicon.isBrowser(snap.bundleID) {
                Log.info("Operate round=\(round) browser still unreadable — ending")
                traceLines.append("round \(round): browser unreadable")
                finish(.failed(Copy.browserUnreadable))
                return
            }
            state = .planning
            epoch += 1
            onProgress?(.planning(round: round))
            let snapshot = screen?.snapshot
            let image = screen?.image
            if screen?.visionBlocked == true { visionBlocked = true }
            let t0 = deps.clock()
            // 第一轮用规划器自己的超时；后面几轮不许把整次拖过总上限
            let timeout = round == 1 ? DesktopPlanner.timeout
                : min(DesktopPlanner.timeout, Swift.max(DesktopAgent.minPlanSeconds, DesktopAgent.maxRunSeconds - elapsed))
            let input = PlanInput(utterance: utterance, snapshot: snapshot, history: history, image: image,
                                  timeout: timeout, apps: deps.appContext(), notes: notes)
            let myEpoch = epoch
            cancelPlan = deps.plan(input) { [weak self] result in
                guard let self = self, self.state == .planning, self.epoch == myEpoch else { return }
                self.cancelPlan = nil
                let ms = Int((self.deps.clock() - t0) * 1000)
                switch result {
                case .failure(let error):
                    Log.info("Operate round=\(self.round) plan failed ms=\(ms)")
                    self.traceLines.append("round \(self.round): plan failed")
                    self.finish(.failed(error.message))
                case .success(let plan):
                    self.planned(plan, snapshot: snapshot, hasImage: image != nil, ms: ms)
                }
            }
        }

        private func planned(_ plan: DesktopPlan, snapshot: UISnapshot?, hasImage: Bool, ms: Int) {
            if plan.expectsAudio { playbackRequested = true }
            // 后面几轮：没有新动作
            if plan.actions.isEmpty {
                Log.info("Operate round=\(round) plan ms=\(ms) actions=0 done=\(plan.done)")
                traceLines.append("round \(round): (no actions) | done=\(plan.done)")
                if plan.done, round > 1 {
                    finishDone()
                } else {
                    finish(.stoppedBeforeFinalStep(Copy.stuck))
                }
                return
            }
            // 按的全是已经显示着的标签页（= on）：按了也不变，等于「已经到了」。
            // 2026-12-15 真机：Scroll & Zoom 已选中、Natural scrolling 已列出，DeepSeek 还去按那个标签页
            if round > 1, let snapshot, Self.onlyPressesShowingTabs(plan.actions, snapshot: snapshot) {
                Log.info("Operate round=\(round) plan ms=\(ms) only presses the tab already showing — done")
                traceLines.append("round \(round): presses the tab already showing — done")
                finishDone()
                return
            }
            // 原样重复上一轮：模型在原地打转
            if let previous = previousActions, previous == plan.actions {
                // 系统设置里多给一次机会：告诉它再按也没用，去用搜索框（提示词第 18 条）
                if let bundle = snapshot?.bundleID, SafetyLexicon.systemSettingsBundles.contains(bundle.lowercased()),
                   !settingsNudged, !interrupted,
                   round < DesktopAgent.maxRounds,
                   elapsed + DesktopAgent.minPlanSeconds < DesktopAgent.maxRunSeconds {
                    settingsNudged = true
                    notes.append(Self.settingsRepeatNote)
                    Log.info("Operate round=\(round) plan ms=\(ms) repeats previous round in System Settings — one more round")
                    traceLines.append("round \(round): repeats the previous round — one more round with a note")
                    // previousActions 保留：下一轮还是这一下就按「原地打转」收手
                    settle(baseline: nil, expectChange: false, expectWeb: false)
                    return
                }
                Log.info("Operate round=\(round) plan ms=\(ms) repeats previous round — ending")
                traceLines.append("round \(round): repeats the previous round")
                finish(.stoppedBeforeFinalStep(Copy.stuck))
                return
            }
            previousActions = plan.actions
            let safety = deps.evaluate(plan, snapshot,
                                       SafetyContext(hasImage: hasImage, searchTypedInBundle: searchTypedInBundle))
            let count = safety.executableCount(of: plan)
            traceLines.append(OperateTraceText.round(round, plan: plan, snapshot: snapshot, safety: Self.kind(safety)))
            Log.info("Operate round=\(round) plan ms=\(ms) actions=\(plan.actions.count) done=\(plan.done)"
                     + " safety=\(Self.kind(safety)) executable=\(count) screen=\(snapshot != nil)"
                     + " elements=\(snapshot?.elements.count ?? 0) image=\(hasImage)")
            if case .refuse(let reason) = safety {
                finish(.refused(reason))
                return
            }
            state = .executing
            epoch += 1
            execute(Array(plan.actions.prefix(count)), index: 0, plan: plan, safety: safety)
        }

        // MARK: 做

        private func execute(_ actions: [DesktopAction], index: Int, plan: DesktopPlan, safety: SafetyOutcome) {
            guard state == .executing else { return }  // 取消了
            guard index < actions.count else {
                roundFinished(actions: actions, plan: plan, safety: safety)
                return
            }
            if interrupted {
                finish(.stoppedBeforeFinalStep(Copy.interrupted))
                return
            }
            let action = actions[index]
            let t0 = deps.clock()
            onProgress?(.executing(step: history.count + 1))
            let myEpoch = epoch
            let next: (ActionOutcome) -> Void = { [weak self] outcome in
                guard let self = self, self.state == .executing, self.epoch == myEpoch else { return }
                Log.info("Operate round=\(self.round) action #\(index) kind=\(SystemActions.kind(action))"
                         + " outcome=\(SystemActions.kind(outcome)) ms=\(Int((self.deps.clock() - t0) * 1000))")
                self.history.append(PlanStep(action: action, outcome: outcome))
                self.executedActions.append(MusicPause.Executed(
                    action: action,
                    frontBundleID: SystemActions.handles(action) ? nil : self.screen?.snapshot.bundleID))
                self.traceLines.append(OperateTraceText.step(self.history.count, action: action, outcome: outcome))
                // 界面在规划期间变了（元素没了 / 换了名字）：这一步没动手。不收工，重新看一眼再规划一次
                // （每次操作至多一次，免得在一直变的页面上打转）
                if outcome == .failed(UIAccessCopy.screenChanged), !self.staleReplanned, !self.interrupted,
                   self.round < DesktopAgent.maxRounds,
                   self.elapsed + DesktopAgent.minPlanSeconds < DesktopAgent.maxRunSeconds {
                    self.staleReplanned = true
                    Log.info("Operate round=\(self.round) action #\(index) hit a changed screen — re-planning")
                    self.previousActions = nil
                    self.settle(baseline: nil, expectChange: false, expectWeb: false)
                    return
                }
                guard case .done(let message) = outcome else {
                    self.finish(outcome)
                    return
                }
                self.lastDone = message
                if case .say = action { self.lastSpoken = true } else { self.lastSpoken = false }
                self.execute(actions, index: index + 1, plan: plan, safety: safety)
            }
            switch action {
            case .say(let text):
                next(.done(text))
            case _ where SystemActions.handles(action):
                deps.system(action, next)
            case _ where UIActionExecutor.handles(action) || VisionExecutor.handles(action):
                guard let screen = screen else {
                    // SafetyPolicy 在没有界面时已经拒掉界面动作；这里只是兜底
                    next(.refused(SafetyPolicy.Copy.noScreen))
                    return
                }
                // 2026-12-15 真机：「把 True Tone 打开」，开关明明 = on，两家模型都还是按了（按下去就关了）
                if let already = Self.switchAlreadyInState(action, snapshot: screen.snapshot, utterance: utterance) {
                    next(.done(already))
                    return
                }
                screen.perform(action, next)
            default:
                next(.failed(UIAccessCopy.notUIAction))
            }
        }

        /// 按的是开关、说的是「打开 / 关掉」、开关已经是那个状态 → 不按，返回要说的话
        static func switchAlreadyInState(_ action: DesktopAction, snapshot: UISnapshot, utterance: String) -> String? {
            guard case .press(let ref) = action,
                  let element = snapshot.elements.first(where: { $0.ref == ref }),
                  ["AXSwitch", "AXToggle", "AXCheckBox"].contains(element.role),
                  let value = element.value, value == "on" || value == "off",
                  let wanted = SafetyLexicon.wantedSwitchState(utterance),
                  (value == "on") == wanted else { return nil }
            return Copy.switchAlready(element.label, on: wanted)
        }

        /// 这一轮能做的都做完了：结束，还是再看一眼屏幕开下一轮
        private func roundFinished(actions: [DesktopAction], plan: DesktopPlan, safety: SafetyOutcome) {
            searchTypedInBundle = Self.searchTypingBundle(executed: actions, plan: plan, snapshot: screen?.snapshot)
            var wantsMore = !plan.done
            if case .stopBefore(_, let reason) = safety {
                // 「已切换窗口」那种停：不是最后一步，只是模型在换屏之后还接着猜了界面动作——
                // 做完切换之前的部分，下一轮对着新屏幕重新规划（新一轮照样过安全规则）
                if reason == SafetyPolicy.Copy.contextChanged {
                    wantsMore = true
                } else {
                    let text = actions.isEmpty && history.isEmpty ? reason : Copy.stoppedAfterWork(reason)
                    finish(.stoppedBeforeFinalStep(text))
                    return
                }
            }
            // 交给 Claude 之后整件事归 Claude：不再看新屏幕、不再往它的输入框里写（2026-12-15 真机：
            // 模型交接后说 done=false，第二轮把同一段话又 setValue 进 Claude 的输入框）
            let handedOff = actions.contains { if case .handoffToClaude = $0 { return true }; return false }
            if handedOff, wantsMore {
                Log.info("Operate round=\(round) handed off to Claude — ending the run")
                wantsMore = false
            }
            // 兜底：模型说 done=true，但这一轮是以「打开 App / 网页 / 文件夹」收尾、而用户的话里有
            // 「然后 / 再 / and then」——2026-12-15 真机：开完网页就停，后半句永远没做。再看一眼新屏幕问一次，
            // 没剩下的模型回 {"actions":[],"done":true}。每次至多一次；没有接续词的「打开 X」不受影响
            if !wantsMore, !handedOff, !forcedFollowUp, Self.endsOnOpen(actions), SafetyLexicon.chainsSteps(utterance),
               round < DesktopAgent.maxRounds, elapsed + DesktopAgent.minPlanSeconds < DesktopAgent.maxRunSeconds {
                forcedFollowUp = true
                wantsMore = true
                Log.info("Operate round=\(round) done=true after an open in a chained request — looking once more")
            }
            guard wantsMore else {
                finishDone()
                return
            }
            if interrupted {
                finish(.stoppedBeforeFinalStep(Copy.interrupted))
                return
            }
            guard round < DesktopAgent.maxRounds else {
                Log.info("Operate run hit round limit rounds=\(round)")
                finish(.stoppedBeforeFinalStep(Copy.roundLimit))
                return
            }
            guard elapsed + DesktopAgent.minPlanSeconds < DesktopAgent.maxRunSeconds else {
                Log.info("Operate run hit time limit ms=\(elapsedMs)")
                finish(.stoppedBeforeFinalStep(Copy.timeLimit))
                return
            }
            let expectChange = actions.contains(where: SafetyPolicy.switchesContext)
            let expectWeb = actions.contains { if case .openURL = $0 { return true }; return false }
            settle(baseline: screen.map { ScreenSettle.Sample($0) }, expectChange: expectChange,
                   expectWeb: expectWeb)
        }

        // MARK: 看（等界面稳定）

        private func settle(baseline: ScreenSettle.Sample?, expectChange: Bool, expectWeb: Bool) {
            state = .settling
            epoch += 1
            onProgress?(.looking(round: round + 1))
            let myEpoch = epoch
            let t0 = deps.clock()
            var samples: [ScreenSettle.Sample] = []

            func tick() {
                deps.after(ScreenSettle.interval) { [weak self] in
                    guard let self = self, self.state == .settling, self.epoch == myEpoch else { return }
                    if self.elapsed >= DesktopAgent.maxRunSeconds {
                        Log.info("Operate run hit time limit while settling ms=\(self.elapsedMs)")
                        self.finish(.stoppedBeforeFinalStep(Copy.timeLimit))
                        return
                    }
                    // 读当前前台（nil）：MicType 自己在前台时读取方会拒绝，得到「没有界面」
                    self.deps.capture(nil) { [weak self] screen in
                        guard let self = self, self.state == .settling, self.epoch == myEpoch else { return }
                        samples.append(ScreenSettle.Sample(screen))
                        let waited = self.deps.clock() - t0
                        let decision = ScreenSettle.decide(baseline: baseline, samples: samples,
                                                           elapsed: waited, expectChange: expectChange,
                                                           expectWeb: expectWeb)
                        switch decision {
                        case .waitMore:
                            tick()
                        case .stable, .giveUp:
                            Log.info("Operate settle round=\(self.round + 1) samples=\(samples.count)"
                                     + " ms=\(Int(waited * 1000)) result=\(decision)"
                                     + " screen=\(screen != nil) elements=\(screen?.snapshot.elements.count ?? 0)"
                                     + " web=\(screen?.snapshot.webElementCount ?? 0)"
                                     + (screen?.image != nil ? " vision=true" : ""))
                            self.screen = screen
                            self.round += 1
                            self.planRound()
                        }
                    }
                }
            }
            tick()
        }

        // MARK: 播放核对

        /// 这次动过手的播放器窗口（最后一个在它窗口里执行的界面 / 截图动作）；没有 = 不核对
        var playerActedIn: String? {
            let players = Set(SystemMediaPlan.Player.allCases.map { $0.bundleID.lowercased() })
            return executedActions.reversed().compactMap(\.frontBundleID)
                .first { players.contains($0.lowercased()) }
        }

        /// 计划说做完了。要播放的请求（模型在回复里声明 expectsAudio）且在播放器窗口里动过手：
        /// 先听一下播放器有没有出声——出声才算完成；没出声且还有余量就带一句事实再规划一轮；
        /// 还是没出声就如实说没放起来，绝不报「已点击」
        private func finishDone() {
            guard playbackRequested, let player = playerActedIn else {
                finish(.done(lastDone ?? Copy.done), spoken: lastSpoken)
                return
            }
            state = .settling
            epoch += 1
            let myEpoch = epoch
            let t0 = deps.clock()
            deps.audioPlaying(player) { [weak self] playing in
                guard let self = self, self.state == .settling, self.epoch == myEpoch else { return }
                Log.info("Operate playback check round=\(self.round) playing=\(playing.map { "\($0)" } ?? "unknown")"
                         + " ms=\(Int((self.deps.clock() - t0) * 1000))")
                // 读不到（nil）：没法核对，按原来的「已完成」
                if playing != false {
                    self.finish(.done(self.lastDone ?? Copy.done), spoken: self.lastSpoken)
                    return
                }
                if !self.playbackRetried, !self.interrupted, self.round < DesktopAgent.maxRounds,
                   self.elapsed + DesktopAgent.minPlanSeconds < DesktopAgent.maxRunSeconds {
                    self.playbackRetried = true
                    self.notes.append(Self.noSoundNote)
                    self.traceLines.append("round \(self.round): no sound from the player yet — one more round")
                    self.previousActions = nil
                    self.settle(baseline: nil, expectChange: false, expectWeb: false)
                    return
                }
                self.traceLines.append("round \(self.round): no sound from the player")
                self.finish(.failed(Copy.playbackNotStarted))
            }
        }

        /// 系统设置里原样重复上一轮时给模型的话（英文，不含屏幕文字）
        static let settingsRepeatNote = "pressing that again changes nothing: it does not lead to the setting."
            + " Use the System Settings search field (rule 18), or say that the setting is not there."

        /// 这一轮只是去按已经显示着的标签页
        static func onlyPressesShowingTabs(_ actions: [DesktopAction], snapshot: UISnapshot) -> Bool {
            !actions.isEmpty && actions.allSatisfy { action in
                guard case .press(let ref) = action,
                      let e = snapshot.elements.first(where: { $0.ref == ref }) else { return false }
                return e.role == "AXTab" && e.value == "on"
            }
        }

        /// 给模型的事实（英文，与提示词同语言；不含任何屏幕文字）
        static let noSoundNote = "the player is not making any sound yet: playback has not started."
            + " Look at the screenshot and click what starts playback (rule 17); do not repeat a click that did not start it."

        // MARK: 收

        private func finish(_ outcome: ActionOutcome, spoken: Bool = false) {
            guard let completion = completion else { return }
            var outcome = outcome
            var spoken = spoken
            // 窗口读不到、又没给屏幕录制权限：只要这次没真正办成，就把「去哪开权限」当面说清
            if visionBlocked, spoken || Self.isFailure(outcome) {
                outcome = .refused(Copy.visionBlocked)
                spoken = false
            }
            state = .finished
            epoch += 1
            self.completion = nil
            let report = Report(outcome: outcome, executed: history.count, spoken: spoken, rounds: round)
            Log.info("Operate run result=\(SystemActions.kind(outcome)) executed=\(report.executed)"
                     + " rounds=\(round) spoken=\(spoken) ms=\(elapsedMs)")
            deps.record(OperateTrace(utterance: utterance, lines: traceLines,
                                     result: OperateTraceText.outcome(outcome, limit: 300) + (spoken ? " (spoken)" : "")))
            completion(report)
        }

        static func isFailure(_ outcome: ActionOutcome) -> Bool {
            switch outcome {
            case .done, .stoppedBeforeFinalStep: return false
            case .refused, .failed: return true
            }
        }

        static func kind(_ safety: SafetyOutcome) -> String {
            switch safety {
            case .allowAll: return "allowAll"
            case .stopBefore(let index, _): return "stopBefore@\(index)"
            case .refuse: return "refuse"
            }
        }
    }
}

/// 动了手之后，等界面「稳定」再读：纯函数，单测钉住。
/// Chrome 这类页面是一点一点长出来的，刚 openURL 完就读，读到的是半张页面（或者还是旧页面）。
/// 判据：每隔 `interval` 读一次，相邻两次的「指纹」（前台 App、窗口标题、元素个数、读不读得到）相同 = 稳定；
/// 动作本该换屏（openApp / openURL …）而指纹还跟动手前一模一样 = 还没换过来，接着等；
/// 读到 0 个元素的可读窗口在头 `emptyGrace` 秒内不算稳定（页面多半还在加载）；
/// 最多等 `cap` 秒，到点就拿最后一次读到的用（giveUp）。
enum ScreenSettle {

    struct Sample: Equatable {
        /// nil = 这次没读到界面（没权限 / 前台是 MicType 自己 …）
        var bundleID: String?
        var windowTitle: String?
        var elementCount: Int
        var unreadable: Bool
        /// 网页内容里的元素个数（见 UISnapshot.webElementCount）
        var webElements: Int
        /// 截图窗口（读不到的 App）的缩略灰度图（VisionSignature）；读得到的窗口为空
        var imageSignature: [UInt8]

        init(bundleID: String?, windowTitle: String?, elementCount: Int, unreadable: Bool, webElements: Int = 0,
             imageSignature: [UInt8] = []) {
            self.bundleID = bundleID
            self.windowTitle = windowTitle
            self.elementCount = elementCount
            self.unreadable = unreadable
            self.webElements = webElements
            self.imageSignature = imageSignature
        }

        init(_ snapshot: UISnapshot?, imageSignature: [UInt8] = []) {
            self.init(bundleID: snapshot?.bundleID, windowTitle: snapshot?.windowTitle,
                      elementCount: snapshot?.elements.count ?? 0, unreadable: snapshot?.windowUnreadable ?? false,
                      webElements: snapshot?.webElementCount ?? 0, imageSignature: imageSignature)
        }

        init(_ screen: DesktopAgent.Screen?) {
            self.init(screen?.snapshot, imageSignature: screen?.image?.signature ?? [])
        }

        /// 「同一个画面」：文字面完全一样；有截图的再比截图（容许光标闪烁这类零星变化）
        func looksSame(as other: Sample) -> Bool {
            guard bundleID == other.bundleID, windowTitle == other.windowTitle, elementCount == other.elementCount,
                  unreadable == other.unreadable, webElements == other.webElements else { return false }
            if imageSignature.isEmpty && other.imageSignature.isEmpty { return true }
            return VisionSignature.same(imageSignature, other.imageSignature)
        }
    }

    enum Decision: String, Equatable {
        case waitMore, stable, giveUp
    }

    static let interval: TimeInterval = 0.3
    static let cap: TimeInterval = 2.0
    static let emptyGrace: TimeInterval = 1.0
    /// 系统设置弹出的小窗（夜览选项这类 sheet）：2026-12-15 真机，点开 2 s 后还一个元素都读不到，
    /// 按 emptyGrace 判了稳定，下一轮对着空白界面规划、走开了。系统设置的空界面多等一会儿
    static let settingsEmptyGrace: TimeInterval = 3.5
    /// 刚开了网页：网页内容里一个元素都还没有时最多等多久（之后照样拿最后一次读到的）
    static let webCap: TimeInterval = 3.0
    /// 截图窗口（读不到的 App，元素数恒为 0）：点完至少等这么久再看稳不稳——
    /// 2026-12-15 网易云真机：0.8 s 就判了稳定，歌单还在转圈就去点「播放全部」
    static let visionMinWait: TimeInterval = 1.5
    /// 截图窗口最多等多久（画面一直在动，比如转圈、动画）
    static let visionCap: TimeInterval = 4.0
    /// 浏览器读不到（树还没建好）时最多等多久：浏览器不截图，只能等树。2026-12-15 实测见报告：
    /// 冷启动的 Chrome 网页内容约 2 s 后可读；已在运行、从没开过树的，开启后要等 Chromium 的 2 s 去抖
    static let browserCap: TimeInterval = 6.0

    /// expectWeb = 这一轮执行过 openURL：浏览器的工具栏一直都在，元素总数不为 0 不代表页面出来了——
    /// 要等网页内容（AXWebArea 之下）里有元素，最多 webCap 秒
    static func decide(baseline: Sample?, samples: [Sample], elapsed: TimeInterval,
                       expectChange: Bool, expectWeb: Bool = false) -> Decision {
        let vision = samples.last.map { !$0.imageSignature.isEmpty } ?? false
        if samples.count >= 2, let last = samples.last, samples[samples.count - 2].looksSame(as: last) {
            let unchanged = expectChange && baseline.map { last.looksSame(as: $0) } == true
            let stillLoading = last.bundleID != nil && !last.unreadable && last.elementCount == 0
                && elapsed < (isSettings(last) ? settingsEmptyGrace : emptyGrace)
            // 读不到也算「还没出来」：2026-12-15 真机，Chrome 开网页后前一秒焦点窗口常读不到（elements=0
            // unreadable），原先当场判稳定，下一轮只拿到一张工具栏截图
            let pageNotYet = expectWeb && last.bundleID != nil && last.webElements == 0
                && elapsed < webCap
            // 网页是一块一块出来的（2026-12-15 真机：Google 结果页 0 → 10 → 10 就判了稳定，结果还没出）：
            // 开网页后要连续三次一样（约 0.6 s 没变化）才算稳定，仍受 webCap 管
            let webStillGrowing = expectWeb && elapsed < webCap
                && !(samples.count >= 3 && samples[samples.count - 3].looksSame(as: last))
            // 截图窗口：连续三张截图几乎一样（见 VisionSignature，约 0.6 s 没变化）且已过最短等待才算稳。
            // 2026-12-15 真机测网易云加载转圈：相邻两张常常一样（转圈和采样间隔对上了），只比两张会提前判稳
            // 浏览器读不到：不截图（VisionPolicy），等树建好，最多 browserCap
            let browserNotReady = SafetyLexicon.isBrowser(last.bundleID) && last.unreadable && elapsed < browserCap
            let visionTooEarly = vision && (elapsed < visionMinWait
                || !(samples.count >= 3 && samples[samples.count - 3].looksSame(as: last)))
            if !unchanged && !stillLoading && !pageNotYet && !webStillGrowing && !visionTooEarly && !browserNotReady {
                return .stable
            }
        }
        let browserUnreadable = samples.last.map { SafetyLexicon.isBrowser($0.bundleID) && $0.unreadable } ?? false
        let settingsEmpty = samples.last.map { isSettings($0) && !$0.unreadable && $0.elementCount == 0 } ?? false
        let limit = browserUnreadable ? browserCap
            : (vision ? visionCap : (expectWeb ? webCap : (settingsEmpty ? settingsEmptyGrace : cap)))
        return elapsed >= limit ? .giveUp : .waitMore
    }

    private static func isSettings(_ sample: Sample) -> Bool {
        sample.bundleID.map { SafetyLexicon.systemSettingsBundles.contains($0.lowercased()) } ?? false
    }
}
