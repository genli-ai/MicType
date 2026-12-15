import Foundation

/// 左 Option「操作模式」的手势判定：纯值类型，不碰 AppKit、不开定时器，所以能单测。
///
/// 左 Option 是 macOS 里用得最多的修饰键之一（⌥+字母、⌥+方向键、⌥-点击 / 拖拽 / 滚动），
/// 误触发是头号风险，所以规矩和右 Option 刻意不同：
/// - **按下不录音**：单独按住满 0.6 s 之前什么都不发生（不开麦、不弹悬浮窗、不响）；
/// - 按下时必须没有别的修饰键、App 空闲；之后 0.6 s 内来了**任何**别的输入就静默作废；
/// - 满 0.6 s 才升级（promote），松开 = 这句话说完（end）；
/// - 升级之后误触别的键不作废（和指令模式一样：用户正在说话，不该被吞掉）。
///
/// 定时器由驱动方（HotkeyManager）自己开：这里只说「该开 / 该停」，到点了再喂回 .holdTimerFired。
struct OperateGesture: Equatable {

    enum State: Equatable {
        case idle
        /// 左 Option 单独按着，还没满 0.6 s
        case candidate
        /// 已升级成操作模式，正在录音，等松开
        case active
    }

    enum Input: Equatable {
        /// 左 Option 按下沿。otherModifiersHeld：按下这一刻别的修饰键（含右 Option）是否按着；
        /// appIdle：没在录音、没在处理
        case leftOptionDown(otherModifiersHeld: Bool, appIdle: Bool)
        case leftOptionUp
        /// 任何别的输入：keyDown、别的修饰键变化（含右 Option）、鼠标按下、滚轮、亮度音量键
        case otherInput
        /// 0.6 s 到点。appIdle 再核一次：这 0.6 s 里可能有菜单等别的入口开了录音
        case holdTimerFired(appIdle: Bool)
        /// 这一轮被外部收掉了（Esc 取消等）：回到空闲，松开时不再发 end
        case reset
    }

    enum Output: Equatable {
        case none
        case startHoldTimer
        case cancelHoldTimer
        case promote
        case end
    }

    /// 按住多久升级。与右 Option 的指令模式同一个数，用户只需要记一种「按住」
    static let holdSeconds: Double = 0.6

    private(set) var state: State = .idle

    mutating func handle(_ input: Input) -> Output {
        switch (state, input) {
        case (.idle, .leftOptionDown(let others, let idle)):
            guard !others, idle else { return .none }
            state = .candidate
            return .startHoldTimer

        case (.candidate, .leftOptionDown(let others, let idle)):
            // 没收到松开就又来一个按下（事件丢了）：按新的一次重新计时，条件不满足就作废
            guard !others, idle else {
                state = .idle
                return .cancelHoldTimer
            }
            return .startHoldTimer

        case (.candidate, .leftOptionUp), (.candidate, .otherInput), (.candidate, .reset):
            // 0.6 s 内松开或被打断：什么都没发生过，静默收掉
            state = .idle
            return .cancelHoldTimer

        case (.candidate, .holdTimerFired(let idle)):
            guard idle else {
                state = .idle
                return .none
            }
            state = .active
            return .promote

        case (.active, .leftOptionUp):
            state = .idle
            return .end

        case (.active, .reset):
            state = .idle
            return .none

        default:
            // idle 下的松开 / 别的输入 / 过期的定时器；active 下的误触与重复按下：一律不理
            return .none
        }
    }
}

/// 免按键操作录音（Siri / 快捷指令 → mictype://operate）什么时候收尾：纯函数，单测钉住。
/// 「听到人声」沿用录音电平回调里那套判定（DictationController.speechDetected / lastLoudAt，
/// 含开始音回声闸门），这里只决定拿它们怎么办。
enum OperateHandsFreeStop {

    enum Decision: Equatable {
        case keepListening
        /// 说完了（停顿够久，或到了硬上限）：照常识别 → 规划
        case finish
        /// 一直没开口：整轮取消，不送识别
        case cancelNoSpeech
    }

    /// 开口之后停顿这么久 = 说完了
    static let silenceAfterSpeech: Double = 1.2
    /// 一句操作指令的硬上限
    static let hardCap: Double = 15
    /// 这么久都没听到人声 = 没打算说（误唤醒）
    static let noSpeechTimeout: Double = 5

    /// - elapsed：开录到现在的秒数
    /// - speechDetected：开录以来是否听到过人声
    /// - quietFor：距最后一次听到人声的秒数（没听到过为 nil）
    static func decide(elapsed: Double, speechDetected: Bool, quietFor: Double?) -> Decision {
        guard speechDetected, let quiet = quietFor else {
            return elapsed >= noSpeechTimeout ? .cancelNoSpeech : .keepListening
        }
        if elapsed >= hardCap { return .finish }
        return quiet >= silenceAfterSpeech ? .finish : .keepListening
    }
}
