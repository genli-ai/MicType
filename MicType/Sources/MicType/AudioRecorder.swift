import AudioToolbox
import Foundation

/// 一次录音会话的采样缓冲。tap 闭包直接捕获它，不经过 AudioRecorder 的属性——
/// 音频线程于是只碰这一个对象和它自己的锁；stop() 换掉会话之后，那一次还没返回的
/// tap 回调最多往旧缓冲里多写几十毫秒，污染不到下一次录音。
private final class RecordingBuffer {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var receivedAny = false

    /// 返回这是不是本次会话的第一块（＝麦克风真的开始收音了）
    func append(_ ptr: UnsafeBufferPointer<Float>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        samples.append(contentsOf: ptr)
        let first = !receivedAny
        receivedAny = true
        return first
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

/// 一次录音的后台半边：开引擎、装 tap、应付换设备、拆引擎。
/// 每次录音新建一个，**作废靠它自己的 cancelled 标记**，不靠任何全局代数。
private final class MicSession {

    enum Event {
        case ready(MicReady)
        case level(Float)
        /// 麦克风起不来 / 换设备后接不回来
        case failed(MTError)
    }

    let queue: DispatchQueue
    let buffer = RecordingBuffer()
    let pressedAt: DispatchTime
    private let createdAt = DispatchTime.now()
    private let makeCapture: () -> MicCapture
    private let makeRoute: () -> MicRoute
    private let allowReroute: Bool

    // MARK: 只在主线程读写

    var isReady = false
    var onReady: ((MicReady) -> Void)?
    var onFailure: ((MTError) -> Void)?
    /// 事件出口（主线程）。启动之前设一次，之后不改
    var onEvent: ((MicSession, Event) -> Void)?

    // MARK: 锁保护（主线程、后台队列、音频线程都会碰）

    private struct Trace {
        var cancelled = false
        var returned = false
        var route: MicRoute?
        var queuedMs: Int?
        var routeMs: Int?
        var engineStartMs: Int?
        var engineStartedAt: DispatchTime?
        var firstAudioAt: DispatchTime?
    }
    private let lock = NSLock()
    private var _trace = Trace()
    private func withTrace<T>(_ body: (inout Trace) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&_trace)
    }

    // MARK: 只在 queue 上读写

    private var capture: MicCapture?
    private var installedFormat: MicFormat?
    private var route = MicRoute(redirectTo: nil, inputName: "unknown", defaultName: "unknown")
    /// 改道之后、第一块音频到达之前，配置又变了几次（见 configurationChanged）
    private var earlyChanges = 0
    /// 这一轮改道已经失败过：之后再来配置变更也不重试。蓝牙启动时格式本来就会变几次，
    /// 每变一次都重走"改道 → 失败 → 退回"会没完没了
    private var rerouteGivenUp = false

    init(queue: DispatchQueue, pressedAt: DispatchTime, allowReroute: Bool,
         makeCapture: @escaping () -> MicCapture, makeRoute: @escaping () -> MicRoute) {
        self.queue = queue
        self.pressedAt = pressedAt
        self.allowReroute = allowReroute
        self.makeCapture = makeCapture
        self.makeRoute = makeRoute
    }

    var isCancelled: Bool { withTrace { $0.cancelled } }
    /// 启动那一步是不是已经返回了（没返回 = 这条队列还被它占着）
    var launchReturned: Bool { withTrace { $0.returned } }
    var wasRerouted: Bool { withTrace { $0.route?.rerouted ?? false } }

    /// 日志字段。每一步各自的耗时，加起来约等于 sincePressMs；没走到的那几步是「-」
    var logFields: String {
        let trace = withTrace { $0 }
        func text(_ ms: Int?) -> String { ms.map(String.init) ?? "-" }
        let firstAudio = trace.firstAudioAt.flatMap { at in
            trace.engineStartedAt.map { Self.ms(from: $0, to: at) }
        }
        return "input=\(trace.route?.inputName ?? "-") default=\(trace.route?.defaultName ?? "-") "
            + "rerouted=\(trace.route?.rerouted ?? false) lidClosed=\(trace.route?.lidClosed ?? false) "
            + "queuedMs=\(text(trace.queuedMs)) routeMs=\(text(trace.routeMs)) "
            + "engineStartMs=\(text(trace.engineStartMs)) firstAudioMs=\(text(firstAudio)) "
            + "sincePressMs=\(Self.ms(from: pressedAt, to: trace.firstAudioAt ?? .now()))"
    }

    private static func ms(from: DispatchTime, to: DispatchTime) -> Int {
        guard to > from else { return 0 }
        return Int((to.uptimeNanoseconds - from.uptimeNanoseconds) / 1_000_000)
    }

    // MARK: 主线程入口

    func launch() { queue.async { self.open() } }

    /// 立刻作废；拆引擎排到后台。启动还卡着时这一下就排在它后面，
    /// 而 open() 自己返回时也会看标记——两头都管，不会留下一只橙点常亮的引擎
    func cancel() {
        withTrace { $0.cancelled = true }
        queue.async { self.tearDown() }
    }

    // MARK: 后台队列

    private func open() {
        withTrace { $0.queuedMs = Self.ms(from: createdAt, to: .now()) }
        // 排队期间就作废了的：一下硬件都不碰
        guard !isCancelled else {
            withTrace { $0.returned = true }
            return
        }
        do {
            try openCapture(reusing: nil, route: resolveRoute())
            withTrace { $0.returned = true }
            if isCancelled {
                tearDown()
                Log.info("Mic closed after a late start (already cancelled) " + logFields)
            }
        } catch {
            withTrace { $0.returned = true }
            tearDown()
            post(.failed((error as? MTError) ?? MTError(UserMessage.recordingStartFailed)))
        }
    }

    private func resolveRoute() -> MicRoute {
        let started = DispatchTime.now()
        var route = makeRoute()
        if !allowReroute || rerouteGivenUp { route = route.withoutRedirect }
        withTrace { if $0.routeMs == nil { $0.routeMs = Self.ms(from: started, to: .now()) } }
        return route
    }

    /// 开引擎。改道没成（格式对不上 / 起不来）→ 用一个**全新的**引擎退回系统默认试一次：
    /// 被换过设备的那个引擎里留着旧设备的格式，接着用就是崩溃的温床
    private func openCapture(reusing old: MicCapture?, route wanted: MicRoute) throws {
        let started = DispatchTime.now()
        withTrace { $0.route = wanted }
        if wanted.rerouted {
            do {
                try openOnce(old ?? makeCapture(), route: wanted, startedAt: started)
                return
            } catch {
                let reason = (error as? MicRerouteRejected)?.reason ?? "engine start failed"
                Log.warn("Mic reroute to \(wanted.inputName) failed — using the system default reason=\(reason)")
                rerouteGivenUp = true
                guard !isCancelled else { return }
                try openOnce(makeCapture(), route: wanted.withoutRedirect, startedAt: started)
                return
            }
        }
        try openOnce(old ?? makeCapture(), route: wanted, startedAt: started)
    }

    private func openOnce(_ capture: MicCapture, route: MicRoute, startedAt: DispatchTime) throws {
        self.route = route
        withTrace { $0.route = route }
        capture.onConfigurationChange = { [weak self, weak capture] in
            guard let self = self else { return }
            // 通知可能在启动途中就来：一律排到这条队列后面，等启动返回了再看
            self.queue.async {
                guard let capture = capture else { return }
                self.configurationChanged(capture)
            }
        }
        // 音频线程只碰缓冲和这个闭包捕获的东西；事件一律回主线程再认会话
        let buffer = self.buffer
        let format: MicFormat
        do {
            format = try capture.open(redirectTo: route.redirectTo) { [weak self] samples in
                let first = buffer.append(samples)
                self?.received(samples, first: first)
            }
        } catch {
            capture.close()
            throw error
        }
        self.capture = capture
        installedFormat = format
        withTrace {
            if $0.engineStartMs == nil {
                $0.engineStartMs = Self.ms(from: startedAt, to: .now())
                $0.engineStartedAt = .now()
            }
        }
        // 前缀不许改：耗时统计脚本按它解析
        Log.info("Audio tap installed rate=\(Int(format.sampleRate)) ch=\(format.channels) "
                 + "input=\(route.inputName) rerouted=\(route.rerouted)")
    }

    /// 输入设备变了：旧 tap 的格式已经对不上，按新格式重开。缓冲不动——用户前半句话必须留着
    private func configurationChanged(_ source: MicCapture) {
        guard let capture = capture, capture === source, !isCancelled else { return }
        let now = capture.currentFormat()
        if capture.isRunning, let now = now, now == installedFormat {
            // 格式没变、引擎还在跑（常见的无害通知）：不打断，避免白白丢一小段音频
            Log.info("Audio configuration change ignored (format unchanged, engine running)")
            return
        }
        let kept = String(format: "%.2f", Double(buffer.count) / 16000.0)
        Log.warn("Audio configuration changed rate=\(Int(now?.sampleRate ?? 0)) ch=\(now?.channels ?? 0)"
                 + " — reinstalling tap (kept \(kept)s)")
        capture.close()
        self.capture = nil

        // 重开时重新选一次设备：录到一半才接上的 AirPods 同样不该把这句话拖进三秒的空白
        var wanted = resolveRoute()
        if wanted.rerouted, route.rerouted, buffer.count == 0 {
            // 改道本身就可能招来一条变更通知，同一个引擎原样再开一次通常就稳了；
            // 还没出声就又变 = 这条路走不通，别来回折腾，退回系统默认
            earlyChanges += 1
            if earlyChanges > 1 {
                Log.warn("Mic reroute unstable before first audio — using the system default")
                rerouteGivenUp = true
                wanted = wanted.withoutRedirect
            }
        }
        // 设备没换就接着用同一个引擎（5.5.0 以前的做法）；换了设备就换新引擎
        let reusable = wanted.redirectTo == route.redirectTo ? capture : nil
        do {
            try openCapture(reusing: reusable, route: wanted)
            if isCancelled { tearDown() }
        } catch {
            Log.error("Audio tap reinstall failed: \((error as? MTError)?.message ?? "\(error)")")
            tearDown()
            post(.failed((error as? MTError) ?? MTError(UserMessage.recordingStartFailed)))
        }
    }

    private func tearDown() {
        capture?.close()
        capture = nil
    }

    // MARK: 音频线程

    private func received(_ samples: UnsafeBufferPointer<Float>, first: Bool) {
        guard !samples.isEmpty else { return }
        if first {
            withTrace { $0.firstAudioAt = .now() }
            post(.ready(MicReady(at: Date(), leadIn: Double(samples.count) / 16000.0)))
        }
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

/// 麦克风录音，产出 16kHz 单声道 Float32（识别模型需要的格式）。
///
/// **对外只在主线程调用，回调也都在主线程**；引擎的创建、启动、停止、重装全在后台队列
/// （见 MicSession）。5.5.0 之前这些在主线程同步跑：蓝牙耳机上 engine.start() 一卡就是 3.1 秒，
/// 悬浮窗、提示音、松键事件全部排队，按住说指令还会被判成轻点。
final class AudioRecorder {

    /// 录音音量回调（0~1），用于悬浮窗波形动画
    var onLevel: ((Float) -> Void)?
    /// 录音期间音频链路不可恢复地断了（换设备后重装 tap 失败）。
    /// 上层应当拿已经录到的采样收尾，而不是干等一个再也不会来数据的录音。
    var onError: ((MTError) -> Void)?

    /// 8 秒还没出声就算启动失败：实测最慢的蓝牙是 3.2 秒，两倍多的余量
    static let defaultReadyTimeout: TimeInterval = 8

    private let makeCapture: () -> MicCapture
    private let makeRoute: () -> MicRoute
    private let readyTimeout: TimeInterval

    private var session: MicSession?
    /// 引擎干活的队列。被某次启动彻底卡死时整条换掉（见 watchdog）
    private var queue = AudioRecorder.makeQueue()
    /// 改用内建麦克风之后一直不出声，这次运行里就别再改了：
    /// 慢三秒的耳机麦克风也好过每次都等满 8 秒再报错
    private var rerouteDisabled = false

    /// 参数只给单测换：假引擎、假路由、短一点的看门狗
    init(makeCapture: @escaping () -> MicCapture = { AVMicCapture() },
         makeRoute: @escaping () -> MicRoute = { MicRoute.current() },
         readyTimeout: TimeInterval = AudioRecorder.defaultReadyTimeout) {
        self.makeCapture = makeCapture
        self.makeRoute = makeRoute
        self.readyTimeout = readyTimeout
    }

    deinit { session?.cancel() }

    private static func makeQueue() -> DispatchQueue {
        DispatchQueue(label: "mictype.microphone", qos: .userInitiated)
    }

    var isRecording: Bool { session != nil }

    /// 立刻返回，麦克风在后台启动。就绪 = **第一块真实音频到达**，不是 engine.start() 返回。
    /// onReady / onFailure 至多来一个、至多一次；stop() 之后一个都不会来。
    func start(pressedAt: DispatchTime = .now(),
               onReady: @escaping (MicReady) -> Void,
               onFailure: @escaping (MTError) -> Void) {
        guard session == nil else { return }
        let session = MicSession(queue: queue, pressedAt: pressedAt, allowReroute: !rerouteDisabled,
                                 makeCapture: makeCapture, makeRoute: makeRoute)
        session.onReady = onReady
        session.onFailure = onFailure
        session.onEvent = { [weak self] session, event in self?.handle(event, from: session) }
        self.session = session
        session.launch()
        DispatchQueue.main.asyncAfter(deadline: .now() + readyTimeout) { [weak self, weak session] in
            guard let self = self, let session = session else { return }
            self.watchdog(session)
        }
    }

    /// 迟到的事件在这里挡掉：不是当前这次录音发出来的，一律当没发生
    private func handle(_ event: MicSession.Event, from session: MicSession) {
        guard session === self.session else { return }
        switch event {
        case .ready(let ready):
            guard !session.isReady else { return }
            session.isReady = true
            Log.info("Mic ready " + session.logFields)
            session.onReady?(ready)
        case .level(let level):
            onLevel?(level)
        case .failed(let error):
            if session.isReady {
                // 引擎已经停了，再"录"下去只有静音。会话留着：上层随后 stop() 依然拿得到
                // 已经录到的采样，用半句话出结果，好过让用户对着死掉的麦克风一直说。
                onError?(MTError(UserMessage.audioDeviceChanged))
            } else {
                Log.warn("Mic start failed " + session.logFields)
                fail(session, with: error)
            }
        }
    }

    private func watchdog(_ session: MicSession) {
        // 这一条**不看会话还在不在**：被用户松手作废的那次启动照样可能把队列占死
        let stuck = !session.launchReturned
        if stuck, session.queue === queue {
            queue = Self.makeQueue()
            Log.warn("Mic queue replaced: a start is still blocked after \(Int(readyTimeout))s")
        }
        guard session === self.session, !session.isReady else { return }
        Log.warn("Mic start timed out blocked=\(stuck) " + session.logFields)
        if session.wasRerouted, !rerouteDisabled {
            rerouteDisabled = true
            Log.warn("Mic reroute disabled for this run (no audio from the built-in microphone)")
        }
        fail(session, with: MTError(UserMessage.recordingStartFailed))
    }

    private func fail(_ session: MicSession, with error: MTError) {
        self.session = nil
        session.cancel()
        session.onFailure?(error)
    }

    /// 停止并**立刻**返回 16kHz 采样。拆引擎在后台做——哪怕它此刻还卡在启动里，也不等。
    func stop() -> [Float] {
        guard let session = session else { return [] }
        self.session = nil
        if !session.isReady { Log.info("Mic start cancelled before ready " + session.logFields) }
        session.cancel()
        return session.buffer.drain()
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
