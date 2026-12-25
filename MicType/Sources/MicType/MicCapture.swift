import AVFoundation

/// 音频引擎那一层的薄接口：录音器（AudioRecorder）只认它，单测塞假引擎进来真跑
/// "启动卡三秒""启动到一半被叫停"这些真机上才有的时序。
///
/// 除了 deliver / dropped 在音频线程回调、onConfigurationChange 在任意线程回调之外，
/// **每个方法都只在录音器的那条后台队列上调**，而且 open 可能一卡就是好几秒。
protocol MicCapture: AnyObject {
    /// 按系统此刻的默认输入装 tap 并启动，返回装 tap 时的格式。一个对象只开一次，重开就换新的。
    /// - deliver: 一块 16 kHz 单声道采样（音频线程）
    /// - dropped: 来了一块但转换不出东西（音频线程）。只计数，不许静默吞掉
    func open(deliver: @escaping (UnsafeBufferPointer<Float>) -> Void,
              dropped: @escaping () -> Void) throws -> MicFormat
    /// 摘 tap、停引擎、放开麦克风。没开着也可以调
    func close()
    var isRunning: Bool { get }
    /// 设备**此刻**的硬件格式（配置变更时拿来和装 tap 时的比）
    func currentFormat() -> MicFormat?
    /// 换设备 / 采样率变了。open 之前设好
    var onConfigurationChange: (() -> Void)? { get set }
}

struct MicFormat: Equatable {
    var sampleRate: Double
    var channels: UInt32
}

/// 装 tap 用什么采样率。纯函数。
///
/// 这里错一次就是**崩溃**：tap 的采样率和硬件对不上时 installTap 抛的是 NSException，Swift 接不住。
/// 而 `outputFormat(forBus:)` 不可信——没有麦克风的 Mac mini 上它照样报 44100 Hz / 2 ch
/// （2026-12-22 实测，拿去装 tap 当场崩），换设备之后它也可能还停在旧设备上。
/// 所以一律以 `inputFormat(forBus:)`（硬件）为准。
enum MicTapFormat {
    /// nil = 没有能用的麦克风
    static func systemDefault(hardware: MicFormat, output: MicFormat) -> MicFormat? {
        guard hardware.sampleRate > 0, hardware.channels > 0, output.channels > 0 else { return nil }
        return MicFormat(sampleRate: hardware.sampleRate, channels: output.channels)
    }

    /// 把上面定好的采样率 / 声道数变成装 tap 用的格式，声道数不限。
    ///
    /// AVAudioFormat 不带声道布局的那个构造器，超过 2 声道一律返回 nil。5.5.1 起就栽在这里：
    /// 用户机器报 3 声道（从哪来的还没证实），连着 4 次录音都起不来。
    /// - output: inputNode 自己报的格式。超过 2 声道、采样率又和硬件一致时直接用它：
    ///   和这条总线自己的格式一模一样，装 tap 就没有对不上的余地（对不上是接不住的崩溃）。
    ///   采样率对不上（换设备后它可能是旧的）才用"离散布局"自己建一个
    static func make(_ format: MicFormat, output: AVAudioFormat? = nil) -> AVAudioFormat? {
        guard format.channels > 2 else {
            return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                 channels: format.channels, interleaved: false)
        }
        if let output = output, output.sampleRate == format.sampleRate, output.channelCount == format.channels,
           output.commonFormat == .pcmFormatFloat32, !output.isInterleaved {
            return output
        }
        guard let layout = AVAudioChannelLayout(
            layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | format.channels) else { return nil }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                             interleaved: false, channelLayout: layout)
    }
}

/// 多声道混成单声道：各声道相加 ÷ 本次录音里**出过声的**声道数。纯逻辑，只在音频线程用。
///
/// 不能交给 AVAudioConverter：它多声道转单声道只取第 0 声道（2026-12-25 实测，2 声道也是），
/// 真麦克风排在聚合设备的后面几个声道时就录成全零。
/// 除数不用总声道数：1 个真麦克风 + 2 个恒为零的虚拟声道会平白低 9.5 dB；
/// 也不能不除：三个声道内容相同就爆音。"出过声"只增不减，音量才不会来回跳。
struct MicDownmix {
    private var heard: [Bool] = []
    var heardCount: Int { heard.filter { $0 }.count }

    /// - stride: 同一声道相邻两个采样隔几个 Float（不交错 = 1，交错 = 声道数）
    mutating func mix(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int,
                      frames: Int, stride: Int, into out: UnsafeMutablePointer<Float>) {
        while heard.count < count { heard.append(false) }
        for i in 0..<frames { out[i] = 0 }
        for c in 0..<count {
            let samples = channels[c]
            var sounding = heard[c]
            for i in 0..<frames {
                let v = samples[i * stride]
                if v != 0 { sounding = true }
                out[i] += v
            }
            heard[c] = sounding
        }
        // 全零时一个都没出过声：输出本来就是零，别去除以 0
        let divisor = heardCount
        guard divisor > 1 else { return }
        for i in 0..<frames { out[i] /= Float(divisor) }
    }
}

/// 一块 tap 音频 → 16 kHz 单声道 Float32（识别要的格式）。每次 open 新建一个，
/// 由 tap 闭包捕获，只在音频线程用
final class MicConverter {
    private let mono: AVAudioFormat
    private let outFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private var downmix = MicDownmix()

    /// - sampleRate: 装 tap 的采样率
    init?(sampleRate: Double) {
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                       channels: 1, interleaved: false),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                            channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: mono, to: outFormat) else { return nil }
        self.mono = mono
        self.outFormat = outFormat
        self.converter = converter
    }

    func convert(_ buffer: AVAudioPCMBuffer,
                 deliver: (UnsafeBufferPointer<Float>) -> Void, dropped: () -> Void) {
        guard let source = singleChannel(buffer) else { return dropped() }
        let ratio = outFormat.sampleRate / source.format.sampleRate
        let capacity = AVAudioFrameCount(Double(source.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return dropped() }

        var consumed = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return source
        }

        var error: NSError?
        let status = converter.convert(to: out, error: &error, withInputFrom: inputBlock)
        guard status != .error, error == nil, let channel = out.floatChannelData else { return dropped() }
        let n = Int(out.frameLength)
        guard n > 0 else { return dropped() }
        deliver(UnsafeBufferPointer(start: channel[0], count: n))
    }

    /// 单声道原样过，不多拷贝。声道数和排列都看这块 buffer 自己的，不信装 tap 时记下的数
    private func singleChannel(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let count = Int(buffer.format.channelCount)
        guard count > 1 else { return buffer }
        guard let channels = buffer.floatChannelData,
              let mixed = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
              let out = mixed.floatChannelData else { return nil }
        mixed.frameLength = buffer.frameLength
        downmix.mix(channels, count: count, frames: Int(buffer.frameLength), stride: buffer.stride, into: out[0])
        return mixed
    }
}

/// 真的那一个：AVAudioEngine
final class AVMicCapture: MicCapture {

    private var engine: AVAudioEngine?
    /// tap 是否还挂在 inputNode 上：空 removeTap 会出问题，关闭前要准确知道
    private var tapInstalled = false
    private var configObserver: NSObjectProtocol?

    var onConfigurationChange: (() -> Void)?

    deinit {
        if let observer = configObserver { NotificationCenter.default.removeObserver(observer) }
    }

    var isRunning: Bool { engine?.isRunning ?? false }

    func currentFormat() -> MicFormat? {
        guard let input = engine?.inputNode else { return nil }
        return MicTapFormat.systemDefault(hardware: Self.format(input.inputFormat(forBus: 0)),
                                          output: Self.format(input.outputFormat(forBus: 0)))
    }

    /// 关键：converter（连同混音状态）作为闭包捕获的**局部常量**交给音频线程，
    /// 实时回调里一个 self 的可变属性都不读——removeTap 不保证 block 已返回，
    /// 读了就会和 close() 并发读写同一引用（TSan 必报，线上表现为偶发崩溃）。
    func open(deliver: @escaping (UnsafeBufferPointer<Float>) -> Void,
              dropped: @escaping () -> Void) throws -> MicFormat {
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let hardware = Self.format(input.inputFormat(forBus: 0))
        let nodeFormat = input.outputFormat(forBus: 0)
        let output = Self.format(nodeFormat)
        guard let format = MicTapFormat.systemDefault(hardware: hardware, output: output) else {
            Log.warn("Audio input has no usable format rate=\(Int(hardware.sampleRate)) ch=\(hardware.channels)")
            throw MTError(UserMessage.noMicrophone)
        }

        // 两边各报了几个声道：tap 用的是 output 的，3 到底从哪来只有对着看才知道
        let reported = "hwRate=\(Int(hardware.sampleRate)) hwCh=\(hardware.channels) "
            + "outRate=\(Int(output.sampleRate)) outCh=\(output.channels)"
        guard let inFormat = MicTapFormat.make(format, output: nodeFormat),
              let converter = MicConverter(sampleRate: format.sampleRate) else {
            Log.warn("Audio setup failed: could not create the formats / converter "
                     + "rate=\(Int(format.sampleRate)) ch=\(format.channels) \(reported)")
            throw MTError(UserMessage.recordingSetupFailed)
        }

        // 观察者要抢在启动之前装：蓝牙耳机就是在启动的那几秒里换的格式
        observe(engine)
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { pcm, _ in
            converter.convert(pcm, deliver: deliver, dropped: dropped)
        }
        tapInstalled = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            close()
            // 系统那句 localizedDescription 只进日志（可能是另一种语言、也可能很长），
            // 悬浮窗上一句话（UX 方案 §3 H）
            Log.warn("Audio engine start failed: " + String(error.localizedDescription.prefix(160)))
            throw MTError(UserMessage.recordingStartFailed)
        }
        Log.info("Audio input opened \(reported)")
        return format
    }

    func close() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        guard let engine = engine else { return }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
    }

    /// 录音途中换设备（插拔 AirPods、切外置声卡、采样率变化）会让 inputNode 换格式，
    /// 旧 tap 从此收不到数据。这里只转告，怎么办由录音器决定
    private func observe(_ engine: AVAudioEngine) {
        if let observer = configObserver { NotificationCenter.default.removeObserver(observer) }
        // 闭包里不碰 self：在这条通知的回调里放掉最后一个引擎引用会死锁（AVAudioEngine 头文件里写着）
        let notify = onConfigurationChange
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in notify?() }
    }

    private static func format(_ f: AVAudioFormat) -> MicFormat {
        MicFormat(sampleRate: f.sampleRate, channels: f.channelCount)
    }
}
