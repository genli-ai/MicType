import Foundation

/// 开录这一段的时序：「手势确认」和「麦克风就绪」谁先谁后都可能（纯状态机，不碰 UI 与硬件）。
///
/// 快设备（48 kHz，93–190 ms）上先就绪、0.6 s 才确认手势；蓝牙耳机上反过来，手势早确认了，
/// 麦克风还要等两三秒。5.5.0 之前引擎在主线程同步启动，两者永远是"先就绪后确认"，
/// 改成后台启动之后四种先后都会真的发生，散在回调里写 if 迟早漏一种。
struct MicStartFlow: Equatable {

    /// 控制器照着做的动作，按数组顺序执行
    enum Step: Equatable {
        /// 悬浮窗现身
        case reveal
        /// 响开始音（同时开回声闸门）。**每轮只会出现一次**，而且一定在就绪之后：
        /// 这一声的意思是"现在说的话录得进去"
        case startCue
        /// 过 preparingDelay 再看一眼要不要显示「麦克风准备中」
        case schedulePreparing
        case hidePreparing
        /// 当面报启动失败
        case reportFailure
    }

    /// 停下来的那一刻，这段录音往哪去
    enum StopRoute: Equatable {
        /// 走正常收尾
        case transcribe
        /// 麦克风还没就绪，一个字都没录到：告诉用户再试一次
        case tellNotReady
        /// 还没对用户现过身：悄悄收掉
        case discard
    }

    /// 快设备上闪一下「准备中」比不显示还糟，所以晚一点才亮
    static let preparingDelay: TimeInterval = 0.25

    private(set) var confirmed = false
    private(set) var ready = false
    private(set) var failed = false
    /// 这一轮亮过「准备中」= 用户真的等过
    private(set) var preparingShown = false

    mutating func gestureConfirmed() -> [Step] {
        guard !confirmed else { return [] }
        confirmed = true
        if failed { return [.reportFailure] }
        return ready ? [.startCue, .reveal] : [.reveal, .schedulePreparing]
    }

    mutating func micReady() -> [Step] {
        guard !ready, !failed else { return [] }
        ready = true
        return confirmed ? [.hidePreparing, .startCue] : []
    }

    /// 启动失败。手势还没确认时返回空：这一下多半只是拿热键当修饰键用，等确认了再报
    mutating func micFailed() -> [Step] {
        guard !ready, !failed else { return [] }
        failed = true
        return confirmed ? [.reportFailure] : []
    }

    /// preparingDelay 到点：还要不要显示「准备中」
    mutating func preparingDue() -> Bool {
        guard confirmed, !ready, !failed else { return false }
        preparingShown = true
        return true
    }

    var stopRoute: StopRoute {
        if ready { return .transcribe }
        return confirmed ? .tellNotReady : .discard
    }

    /// 开始音在**整段录音**里占的采样区间（松手后静音闸门要刨掉它）。
    /// - elapsed: 就绪那一刻到响开始音过了多久；leadIn: 就绪之前已经录进来的那一小截
    static func cueEchoRange(elapsed: TimeInterval, leadIn: Double, gate: Double) -> Range<Int> {
        let from = max(0, elapsed) + max(0, leadIn)
        return Int(from * 16000)..<Int((from + max(0, gate)) * 16000)
    }
}
