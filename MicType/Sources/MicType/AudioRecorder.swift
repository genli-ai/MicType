import Foundation

/// 一次录音会话的采样缓冲。tap 闭包直接捕获它，不经过 AudioRecorder 的属性——
/// 音频线程于是只碰这一个对象和它自己的锁；stop() 换掉会话之后，那一次还没返回的
/// tap 回调最多往旧缓冲里多写几十毫秒，污染不到下一次录音。
private final class RecordingBuffer {
    private let lock = NSLock()
    private var samples: [Float] = []

    func append(_ ptr: UnsafeBufferPointer<Float>) {
        lock.lock()
        samples.append(contentsOf: ptr)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

    /// 取 [start, start+maxCount) 的一段快照，**不清空**（云端实时边录边传用：录音继续，只是看一眼已经录到的）。
    /// maxCount 把切片长度钉死：预览窗口有秒数上限，轮询晚到时这一窗不能跟着变长，
    /// 多出来的尾巴留给下一窗。锁只按住一次 memcpy（20s 音频约 1.3MB，远短于一个 tap 周期），
    /// 音频线程不会被拖垮。
    func slice(from start: Int, maxCount: Int) -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let lower = max(0, start)
        let upper = min(samples.count, lower + max(0, maxCount))
        guard lower < upper else { return [] }
        return Array(samples[lower..<upper])
    }

    func drain() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let result = samples
        samples.removeAll()
        return result
    }
}

/// 麦克风就绪那一刻的事实
struct MicReady {
    /// 第一块真实音频到达的时刻
    let at: Date
    /// 那一块本身有多长（秒）：它是 at **之前**录到的，把时刻换算成采样下标时要加回来
    let leadIn: Double
}

/// 一次录音的结果
struct MicTake {
    let samples: [Float]
    /// 就绪（第一块音频的开头）到停下，墙上的钟走了多少秒。和 samples 的长度一比就知道中间丢没丢
    let wallSeconds: Double

    var recordedSeconds: Double { Double(samples.count) / 16000.0 }
}

extension DispatchTime {
    /// 单调时钟的秒数
    fileprivate var seconds: Double { Double(uptimeNanoseconds) / 1_000_000_000 }
}

/// 引擎干活的一条串行队列，外加"现在这件活干了多久"——开引擎的系统调用可能一去不回
/// （用户 Air 上挂过 584 秒），所以得知道这条队列还能不能用。
private final class MicWorker {
    private let queue = DispatchQueue(label: "mictype.microphone", qos: .userInitiated)
    private let lock = NSLock()
    private var busySince: Double?

    func run(_ job: @escaping () -> Void) {
        queue.async {
            self.mark(DispatchTime.now().seconds)
            job()
            self.mark(nil)
        }
    }

    private func mark(_ time: Double?) {
        lock.lock()
        busySince = time
        lock.unlock()
    }

    /// 手上这件活已经干了多少秒；nil = 闲着
    var busySeconds: Double? {
        lock.lock()
        defer { lock.unlock() }
        return busySince.map { DispatchTime.now().seconds - $0 }
    }
}

/// 一次录音的后台半边：开引擎、装 tap、拆引擎。每次录音新建一个。
///
/// **每开一次引擎就换一个 epoch**，只有当前 epoch 的那只引擎说话算数：
/// 卡在旧队列里的那次启动终于返回时，看见自己过期了就自己关掉；旧引擎迟到的音频块也直接丢，
/// 不会和新引擎的声音叠在一起。作废（cancelled）同理。
private final class MicSession {

    enum Event {
        case ready(MicReady)
        case level(Float)
        /// 开引擎当场报错
        case openFailed(MTError, epoch: Int)
        /// 当前这只引擎的设备 / 格式变了，已经收不到东西
        case configurationChanged(epoch: Int)
    }

    let buffer = RecordingBuffer()
    let pressedAt: DispatchTime
    let startedAt = DispatchTime.now()
    private let makeCapture: () -> MicCapture
    private let inputName: () -> String

    // MARK: 只在主线程读写

    var isReady = false
    /// 已经走过 onError：等上层来收尾，别再动引擎
    var isBroken = false
    var recovery: MicRecovery
    var onReady: ((MicReady) -> Void)?
    var onFailure: ((MTError) -> Void)?
    /// 事件出口（主线程）。启动之前设一次，之后不改
    var onEvent: ((MicSession, Event) -> Void)?
    private var worker: MicWorker?

    // MARK: 锁保护（主线程、后台队列、音频线程都会碰）

    private struct State {
        var cancelled = false
        /// 最新一次开引擎的编号
        var epoch = 0
        /// 最近一次真的轮到执行的编号（== epoch 才说明当前这次已经开始，不是还在排队）
        var begunEpoch = 0
        var capture: MicCapture?
        var format: MicFormat?

        // 日志与断流判据
        var input: String?
        var queuedMs: Int?
        var routeMs: Int?
        var engineStartMs: Int?
        var engineStartedAt: DispatchTime?
        var firstAudioAt: DispatchTime?
        var leadIn: Double = 0
        var lastBlockAt: DispatchTime?
        var longestGap: Double = 0
        var dropped = 0
    }
    private let lock = NSLock()
    private var _state = State()
    private func withState<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&_state)
    }

    init(pressedAt: DispatchTime, limits: MicRecovery.Limits,
         makeCapture: @escaping () -> MicCapture, inputName: @escaping () -> String) {
        self.pressedAt = pressedAt
        self.recovery = MicRecovery(limits: limits)
        self.makeCapture = makeCapture
        self.inputName = inputName
    }

    var epoch: Int { withState { $0.epoch } }
    /// 当前这次开引擎还在队列里排着，一下都没动
    var isQueued: Bool { withState { $0.begunEpoch != $0.epoch } }
    var lastBlockAt: Double? { withState { $0.lastBlockAt?.seconds } }

    private func isCurrent(_ epoch: Int) -> Bool { withState { !$0.cancelled && $0.epoch == epoch } }

    /// 日志字段。每一步各自的耗时，加起来约等于 sincePressMs；没走到的那几步是「-」
    var logFields: String {
        let state = withState { $0 }
        func text(_ ms: Int?) -> String { ms.map(String.init) ?? "-" }
        let firstAudio = state.firstAudioAt.flatMap { at in
            state.engineStartedAt.map { Self.ms(from: $0, to: at) }
        }
        return "input=\(state.input ?? "-") "
            + "queuedMs=\(text(state.queuedMs)) routeMs=\(text(state.routeMs)) "
            + "engineStartMs=\(text(state.engineStartMs)) firstAudioMs=\(text(firstAudio)) "
            + "sincePressMs=\(Self.ms(from: pressedAt, to: state.firstAudioAt ?? .now()))"
    }

    private static func ms(from: DispatchTime, to: DispatchTime) -> Int {
        guard to > from else { return 0 }
        return Int((to.uptimeNanoseconds - from.uptimeNanoseconds) / 1_000_000)
    }

    // MARK: 主线程入口

    /// 开（或重开）引擎。第一次启动、断流、配置变更、换队列，全都走这一个入口
    func open(on worker: MicWorker) {
        self.worker = worker
        let epoch = withState { state -> Int in
            state.epoch += 1
            return state.epoch
        }
        worker.run { self.perform(epoch, on: worker) }
    }

    /// 立刻作废；拆引擎排到后台。开引擎还卡着时这一下就排在它后面，
    /// 而 perform() 自己返回时也会看标记——两头都管，不会留下一只橙点常亮的引擎
    func cancel() {
        withState { $0.cancelled = true }
        worker?.run { self.takeCapture()?.close() }
    }

    /// 停下来那一刻的体检数字（停之前取）。levels 之外的部分都是现成的计数，不占主线程
    func finish(samples: [Float]) -> (take: MicTake, log: String)? {
        let now = DispatchTime.now()
        let state = withState { $0 }
        guard let first = state.firstAudioAt else { return nil }
        let take = MicTake(samples: samples, wallSeconds: now.seconds - first.seconds + state.leadIn)
        let tail = state.lastBlockAt.map { now.seconds - $0.seconds } ?? 0
        let log = "input=\(state.input ?? "-") rate=\(Int(state.format?.sampleRate ?? 0)) "
            + String(format: "wallS=%.1f recordedS=%.1f ", take.wallSeconds, take.recordedSeconds)
            + "reopens=\(recovery.reopens) longestGapMs=\(Int(max(state.longestGap, tail) * 1000)) "
            + "dropped=\(state.dropped)"
        return (take, log)
    }

    // MARK: 后台队列

    private func perform(_ epoch: Int, on worker: MicWorker) {
        // 排队期间就作废 / 被换掉了的：一下硬件都不碰
        guard isCurrent(epoch) else { return }
        withState {
            $0.begunEpoch = epoch
            if $0.queuedMs == nil { $0.queuedMs = Self.ms(from: startedAt, to: .now()) }
        }
        takeCapture()?.close()
        guard isCurrent(epoch) else { return }

        let started = DispatchTime.now()
        let input = inputName()
        let routed = DispatchTime.now()
        withState {
            $0.input = input
            if $0.routeMs == nil { $0.routeMs = Self.ms(from: started, to: routed) }
        }

        // 每次都用**全新的**引擎：断过流的那只报告"在跑、格式没变"却再也不出声，接着用没有意义
        let capture = makeCapture()
        capture.onConfigurationChange = { [weak self, weak capture] in
            // 通知可能在启动途中就来：一律排到这条队列后面，等启动返回了再看
            worker.run {
                guard let self = self, let capture = capture else { return }
                self.checkConfiguration(capture, epoch: epoch)
            }
        }
        let format: MicFormat
        do {
            format = try capture.open(
                deliver: { [weak self] samples in self?.received(samples, epoch: epoch) },
                dropped: { [weak self] in self?.withState { $0.dropped += 1 } })
        } catch {
            capture.close()
            post(.openFailed((error as? MTError) ?? MTError(UserMessage.recordingStartFailed), epoch: epoch))
            return
        }
        let installed = withState { state -> Bool in
            guard !state.cancelled, state.epoch == epoch else { return false }
            state.capture = capture
            state.format = format
            if state.engineStartMs == nil {
                state.engineStartMs = Self.ms(from: routed, to: .now())
                state.engineStartedAt = .now()
            }
            return true
        }
        guard installed else {
            capture.close()
            Log.info("Mic closed after a late start (cancelled or replaced) tookMs="
                     + "\(Self.ms(from: started, to: .now()))")
            return
        }
        // 前缀不许改：耗时统计脚本按它解析
        Log.info("Audio tap installed rate=\(Int(format.sampleRate)) ch=\(format.channels) input=\(input)")
    }

    private func checkConfiguration(_ capture: MicCapture, epoch: Int) {
        let installed = withState { state -> MicFormat? in
            guard !state.cancelled, state.epoch == epoch, state.capture === capture else { return nil }
            return state.format
        }
        guard let installed = installed else { return }
        let now = capture.currentFormat()
        if capture.isRunning, now == installed {
            // 格式没变、引擎还在跑（常见的无害通知）：不打断，避免白白丢一小段音频。
            // 它要是嘴上说在跑、其实不出声了，断流检查一秒后会发现
            Log.info("Audio configuration change ignored (format unchanged, engine running)")
            return
        }
        Log.warn("Audio configuration changed rate=\(Int(now?.sampleRate ?? 0)) ch=\(now?.channels ?? 0)"
                 + " (kept \(String(format: "%.2f", Double(buffer.count) / 16000.0))s)")
        post(.configurationChanged(epoch: epoch))
    }

    private func takeCapture() -> MicCapture? {
        withState { state in
            let capture = state.capture
            state.capture = nil
            return capture
        }
    }

    // MARK: 音频线程

    private func received(_ samples: UnsafeBufferPointer<Float>, epoch: Int) {
        guard !samples.isEmpty else { return }
        let leadIn = Double(samples.count) / 16000.0
        let first = withState { state -> Bool? in
            guard !state.cancelled else { return nil }
            guard state.epoch == epoch else {
                state.dropped += 1
                return nil
            }
            let now = DispatchTime.now()
            if let last = state.lastBlockAt { state.longestGap = max(state.longestGap, now.seconds - last.seconds) }
            state.lastBlockAt = now
            guard state.firstAudioAt == nil else { return false }
            state.firstAudioAt = now
            state.leadIn = leadIn
            return true
        }
        guard let first = first else { return }
        buffer.append(samples)
        if first { post(.ready(MicReady(at: Date(), leadIn: leadIn))) }
        // 计算 RMS 音量
        var sum: Float = 0
        for v in samples { sum += v * v }
        let rms = (sum / Float(samples.count)).squareRoot()
        post(.level(min(1.0, rms * 14)))
    }

    private func post(_ event: Event) {
        DispatchQueue.main.async { self.onEvent?(self, event) }
    }
}

/// 麦克风录音，产出 16kHz 单声道 Float32（识别模型需要的格式）。系统默认输入是什么就用什么。
///
/// **对外只在主线程调用，回调也都在主线程**；引擎的创建、启动、停止、重开全在后台队列
/// （见 MicSession）。5.5.0 之前这些在主线程同步跑：蓝牙耳机上 engine.start() 一卡就是 3.1 秒，
/// 悬浮窗、提示音、松键事件全部排队，按住说指令还会被判成轻点。
final class AudioRecorder {

    struct Timing {
        /// 8 秒还没出声就算启动失败：实测最慢的蓝牙是 3.2 秒，两倍多的余量
        var ready: Double = 8
        /// 队列上一件活干了这么久还没完，就当它回不来了，后面的活换一条队列
        var blocked: Double = 5
        /// 看护定时器多久看一眼
        var tick: Double = 0.25
        var recovery = MicRecovery.Limits()
    }

    /// 录音音量回调（0~1），用于悬浮窗波形动画
    var onLevel: ((Float) -> Void)?
    /// 录音期间音频链路不可恢复地断了（重开也救不回来）。
    /// 上层应当拿已经录到的采样收尾，而不是干等一个再也不会来数据的录音。
    var onError: ((MTError) -> Void)?

    private let makeCapture: () -> MicCapture
    private let inputName: () -> String
    private let timing: Timing

    private var session: MicSession?
    private var worker = MicWorker()
    /// 卡死之后被换下来的队列。留着只为数一数还有几个没返回（见 stuckStarts）
    private var retiredWorkers: [MicWorker] = []
    /// 看护这一次录音的定时器。放主线程：电平回调在断流时本身就停了，后台队列又可能正被卡着
    private var timer: Timer?

    /// 参数只给单测换：假引擎、短一点的时限
    init(makeCapture: @escaping () -> MicCapture = { AVMicCapture() },
         inputName: @escaping () -> String = { MicTransport.currentDefault() },
         timing: Timing = Timing()) {
        self.makeCapture = makeCapture
        self.inputName = inputName
        self.timing = timing
    }

    deinit {
        timer?.invalidate()
        session?.cancel()
    }

    var isRecording: Bool { session != nil }

    /// 立刻返回，麦克风在后台启动。就绪 = **第一块真实音频到达**，不是 engine.start() 返回。
    /// onReady / onFailure 至多来一个、至多一次；stop() 之后一个都不会来。
    func start(pressedAt: DispatchTime = .now(),
               onReady: @escaping (MicReady) -> Void,
               onFailure: @escaping (MTError) -> Void) {
        guard session == nil else { return }
        replaceWorker(ifBusyFor: timing.blocked)
        let session = MicSession(pressedAt: pressedAt, limits: timing.recovery,
                                 makeCapture: makeCapture, inputName: inputName)
        session.onReady = onReady
        session.onFailure = onFailure
        session.onEvent = { [weak self] session, event in self?.handle(event, from: session) }
        self.session = session
        session.open(on: worker)

        let timer = Timer(timeInterval: timing.tick, repeats: true) { [weak self] _ in self?.tick() }
        // .common：菜单展开、拖动窗口时也要照看
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// 迟到的事件在这里挡掉：不是当前这次录音发出来的，一律当没发生
    private func handle(_ event: MicSession.Event, from session: MicSession) {
        guard session === self.session, !session.isBroken else { return }
        switch event {
        case .ready(let ready):
            guard !session.isReady else { return }
            session.isReady = true
            Log.info("Mic ready " + session.logFields)
            session.onReady?(ready)
        case .level(let level):
            onLevel?(level)
        case .openFailed(let error, let epoch):
            guard epoch == session.epoch else { return }
            guard session.isReady else {
                Log.warn("Mic start failed " + session.logFields)
                fail(session, with: error)
                return
            }
            Log.warn("Mic reopen failed reason=\(error.message)")
            act(on: session.recovery.openFailed(), session, reason: "reopen failed")
        case .configurationChanged(let epoch):
            guard epoch == session.epoch else { return }
            act(on: session.recovery.configurationChanged(now: DispatchTime.now().seconds), session,
                reason: "configuration changed")
        }
    }

    private func tick() {
        guard let session = session, !session.isBroken else { return }
        // 自己这次还排着队，前面那件（多半是上一轮的启动）却回不来了：换条队列重新排
        if session.isQueued, replaceWorker(ifBusyFor: timing.blocked) {
            session.open(on: worker)
        }
        let now = DispatchTime.now().seconds
        guard session.isReady, let lastBlockAt = session.lastBlockAt else {
            guard now - session.startedAt.seconds >= timing.ready else { return }
            Log.warn("Mic start timed out blocked=\(worker.busySeconds != nil) " + session.logFields)
            fail(session, with: MTError(UserMessage.recordingStartFailed))
            return
        }
        act(on: session.recovery.check(now: now, lastBlockAt: lastBlockAt), session,
            reason: "no audio for \(Int((now - lastBlockAt) * 1000))ms")
    }

    /// 重开的唯一出口：断流和配置变更都到这里
    private func act(on action: MicRecovery.Action, _ session: MicSession, reason: String) {
        switch action {
        case .none:
            return
        case .reopen:
            Log.warn("Mic reopening #\(session.recovery.reopens) reason=\(reason) "
                     + "kept=\(String(format: "%.2f", recordedDuration))s")
            // 上一次重开等到超时还占着队列 = 卡死了，这一次不能排在它后面
            if session.recovery.failures > 0 { replaceWorker(ifBusyFor: 0) }
            session.open(on: worker)
        case .giveUp:
            Log.error("Mic gave up reopens=\(session.recovery.reopens) reason=\(reason) "
                      + "kept=\(String(format: "%.2f", recordedDuration))s")
            if session.recovery.failures > 0 { replaceWorker(ifBusyFor: 0) }
            guard session.isReady else {
                fail(session, with: MTError(UserMessage.recordingStartFailed))
                return
            }
            // 再"录"下去只有静音。会话留着：上层随后 stop() 依然拿得到已经录到的采样，
            // 用半句话出结果，好过让用户对着死掉的麦克风一直说。
            session.isBroken = true
            stopTimer()
            onError?(MTError(UserMessage.audioDeviceChanged))
        }
    }

    @discardableResult
    private func replaceWorker(ifBusyFor limit: Double) -> Bool {
        guard let busy = worker.busySeconds, busy >= limit else { return false }
        Log.warn("Mic queue replaced: still blocked after \(Int(busy * 1000))ms")
        retiredWorkers = retiredWorkers.filter { $0.busySeconds != nil } + [worker]
        worker = MicWorker()
        return true
    }

    /// 此刻还有几次开 / 关引擎的调用没有返回。2026-12-23 录音"采样数满、内容坏"的那几次，
    /// 全落在一个启动挂了 584 秒的那段时间里（因果未坐实）——下次再坏，先看这个数
    private var stuckStarts: Int {
        (retiredWorkers + [worker]).filter { $0.busySeconds != nil }.count
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func fail(_ session: MicSession, with error: MTError) {
        self.session = nil
        stopTimer()
        session.cancel()
        session.onFailure?(error)
    }

    /// 停止并**立刻**返回 16kHz 采样。拆引擎在后台做——哪怕它此刻还卡在启动或重开里，也不等。
    @discardableResult
    func stop() -> MicTake {
        guard let session = session else { return MicTake(samples: [], wallSeconds: 0) }
        self.session = nil
        stopTimer()
        // 要在 cancel 之前数：cancel 自己就会往队列里排一件拆引擎的活
        let stuck = stuckStarts
        session.cancel()
        let samples = session.buffer.drain()
        guard session.isReady, let (take, log) = session.finish(samples: samples) else {
            Log.info("Mic start cancelled before ready " + session.logFields)
            return MicTake(samples: samples, wallSeconds: 0)
        }
        // 600 秒是 960 万个采样，扫一遍放后台（数组只是多一个引用，不复制）
        DispatchQueue.global(qos: .utility).async {
            let levels = MicHealth.levels(samples)
            Log.info("Mic health \(log) stuckStarts=\(stuck) zeroPct=\(levels.zeroPercent) rmsDb=\(levels.cells.joined(separator: ","))")
        }
        return take
    }

    var recordedDuration: Double {
        Double(session?.buffer.count ?? 0) / 16000.0
    }

    /// 录音进行中读一段已录采样（不消费、不影响录音本身），最多 maxCount 个采样。
    /// 只给云端实时那条路边录边传用——真正要送去识别的永远是 stop() 返回的那一整段。
    func snapshot(fromSampleIndex start: Int, maxCount: Int) -> [Float] {
        session?.buffer.slice(from: max(0, start), maxCount: maxCount) ?? []
    }
}
