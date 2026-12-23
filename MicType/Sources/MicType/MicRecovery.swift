import Foundation

/// 录音途中「断流」的判据与次数（纯状态机，不碰硬件、不读时钟）。时间一律是单调时钟的秒数。
///
/// 证据（用户 Air，2026-12-23 08:16）：耳机中途接上，系统发了配置变更通知，引擎报告"在跑、格式没变"，
/// 之后 25 秒一块音频都没有，松手只拿到 1.36 秒。所以判据只有一条——**多久没收到新的音频块**，
/// 不看 isRunning，也不指望通知。
///
/// 断流重开与配置变更重开都从这里过，所以次数是一起数的，两者不会互相叠加、没完没了。
struct MicRecovery: Equatable {

    enum Action: Equatable {
        case none
        /// 关掉旧引擎，用全新的引擎按当前默认设备重开
        case reopen
        /// 救不回来了：用已经录到的部分收尾
        case giveUp
    }

    struct Limits: Equatable {
        /// 正常每 0.1–0.26 秒一块（蓝牙 16 kHz 上一块就是 0.256 秒），一秒没有就是断了
        var stallAfter: Double = 1.0
        /// 一次重开最多等多久才算失败：蓝牙实测最慢 3.2 秒出声
        var attemptTimeout: Double = 5.0
        var maxFailures = 2
        /// 整次录音的重开总数（断流 + 配置变更）
        var maxReopens = 6
    }

    let limits: Limits
    private(set) var reopens = 0
    /// 连续失败几次了；收到新块清零
    private(set) var failures = 0
    /// 正在等的那次重开是什么时候发起的；nil = 没有在重开
    private(set) var attemptStartedAt: Double?

    init(limits: Limits = Limits()) { self.limits = limits }

    /// 定时器每拍问一次。lastBlockAt = 最近一块音频到达的时刻（重开之后旧引擎迟到的块不算）
    mutating func check(now: Double, lastBlockAt: Double) -> Action {
        if let started = attemptStartedAt {
            if lastBlockAt > started {
                attemptStartedAt = nil
                failures = 0
            } else if now - started < limits.attemptTimeout {
                return .none
            } else {
                attemptStartedAt = nil
                failures += 1
                return failures >= limits.maxFailures ? .giveUp : begin(now: now)
            }
        }
        return now - lastBlockAt >= limits.stallAfter ? begin(now: now) : .none
    }

    /// 当前这只引擎的设备 / 格式变了，已经收不到东西了：不必等满一秒，马上重开。
    /// 正等着出声的那次重开也适用——它刚开好的引擎已经死了，再等只是白等
    mutating func configurationChanged(now: Double) -> Action { begin(now: now) }

    /// 重开当场报错（不是等超时）。不立刻再试：设备正在切换的那几百毫秒里连试两次只会连错两次，
    /// 交给下一拍的断流判据，它自然会隔开
    mutating func openFailed() -> Action {
        guard attemptStartedAt != nil else { return .none }
        attemptStartedAt = nil
        failures += 1
        return failures >= limits.maxFailures ? .giveUp : .none
    }

    private mutating func begin(now: Double) -> Action {
        guard reopens < limits.maxReopens else { return .giveUp }
        reopens += 1
        attemptStartedAt = now
        return .reopen
    }
}

/// 这一段录音"健不健康"：只有数字，**绝不含内容**。
///
/// 证据（用户 Air，2026-12-23 12:54–13:03）：蓝牙麦克风录 229 秒，采样数是满的，两家识别却只认出几个字。
/// 光看日志分不清"录进来的是静音""是坏数据"还是"识别服务出错"，下次靠这一行分。
enum MicHealth {

    static let sampleRate = 16000
    static let cellSeconds = 10
    /// 录音上限 600 秒 ÷ 10
    static let maxCells = 60

    struct Levels: Equatable {
        /// 数值恰好为零的采样占百分之几（整秒的零多半是设备在送静音，不是人没说话）
        var zeroPercent: Int
        /// 每 10 秒一格的 RMS（整数 dBFS；数字静音 -inf，坏数据 nan）
        var cells: [String]
    }

    /// 一趟扫完，不排序不分配大块内存。600 秒是 960 万个采样，**只在后台算**
    static func levels(_ samples: [Float]) -> Levels {
        guard !samples.isEmpty else { return Levels(zeroPercent: 0, cells: []) }
        let cell = sampleRate * cellSeconds
        // 超出上限的零头并进最后一格
        let cellCount = min(maxCells, (samples.count + cell - 1) / cell)
        var zeros = 0
        var cells: [String] = []
        samples.withUnsafeBufferPointer { all in
            for i in 0..<cellCount {
                let end = i == cellCount - 1 ? all.count : (i + 1) * cell
                var sum: Double = 0
                for j in (i * cell)..<end {
                    let v = all[j]
                    if v == 0 { zeros += 1 }
                    sum += Double(v) * Double(v)
                }
                cells.append(decibels(rms: (sum / Double(end - i * cell)).squareRoot()))
            }
        }
        return Levels(zeroPercent: Int((Double(zeros) * 100 / Double(samples.count)).rounded()), cells: cells)
    }

    static func decibels(rms: Double) -> String {
        guard rms.isFinite else { return "nan" }
        guard rms > 0 else { return "-inf" }
        return String(Int((20 * log10(rms)).rounded()))
    }

    /// 录到的比真正过去的时间少了一截：超过 2 秒和一成里较大的那个才说。
    /// 收尾时最后一块还在路上、重开丢的零点几秒，都不值得打扰
    static func missingAudio(wallSeconds: Double, recordedSeconds: Double) -> Bool {
        wallSeconds - recordedSeconds > max(2, wallSeconds * 0.1)
    }

    /// 录了很久却几乎没有字。阈值依据（2026-12-23）：坏的两段是 0.02 和 0.1 字/秒，正常中文 5.4 字/秒
    static func barelyRecognized(seconds: Double, characters: Int) -> Bool {
        seconds >= 30 && Double(characters) / seconds < 0.3
    }
}
