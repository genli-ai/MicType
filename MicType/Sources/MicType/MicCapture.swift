import AudioToolbox
import AVFoundation
import CoreAudio

/// 音频引擎那一层的薄接口：录音器（AudioRecorder）只认它，单测塞假引擎进来真跑
/// "启动卡三秒""启动到一半被叫停"这些真机上才有的时序。
///
/// 除了 deliver 在音频线程回调、onConfigurationChange 在任意线程回调之外，
/// **每个方法都只在录音器的那条后台队列上调**，而且 open 可能一卡就是好几秒。
protocol MicCapture: AnyObject {
    /// （可选）换设备 → 装 tap → 启动，返回装 tap 时的格式。同一个对象 close 之后可以再 open 一次。
    /// - deliver: 一块 16 kHz 单声道采样（音频线程）
    func open(redirectTo device: AudioDeviceID?,
              deliver: @escaping (UnsafeBufferPointer<Float>) -> Void) throws -> MicFormat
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

/// 改用指定设备没成：上层记一行 WARN，用一个全新的引擎退回系统默认
struct MicRerouteRejected: Error {
    let reason: String
}

/// 装 tap 用什么采样率。纯函数。
///
/// 这里错一次就是**崩溃**：tap 的采样率和硬件对不上时 installTap 抛的是 NSException，Swift 接不住。
/// 而 `outputFormat(forBus:)` 不可信——没有麦克风的 Mac mini 上它照样报 44100 Hz / 2 ch
/// （2026-12-22 实测，拿去装 tap 当场崩），换设备之后它也可能还停在旧设备上。
/// 所以一律以 `inputFormat(forBus:)`（硬件）为准。
enum MicTapFormat {
    /// 跟随系统默认：nil = 没有能用的麦克风
    static func systemDefault(hardware: MicFormat, output: MicFormat) -> MicFormat? {
        guard hardware.sampleRate > 0, hardware.channels > 0, output.channels > 0 else { return nil }
        return MicFormat(sampleRate: hardware.sampleRate, channels: output.channels)
    }

    /// 改用了别的设备：硬件采样率还要和那台设备自己报的对得上，对不上（或查不到）就放弃改道
    static func rerouted(hardware: MicFormat, output: MicFormat, nominalRate: Double?) -> MicFormat? {
        guard let nominal = nominalRate, abs(nominal - hardware.sampleRate) < 1 else { return nil }
        return systemDefault(hardware: hardware, output: output)
    }
}

/// 真的那一个：AVAudioEngine
final class AVMicCapture: MicCapture {

    private var engine: AVAudioEngine?
    /// tap 是否还挂在 inputNode 上：空 removeTap 会出问题，重开 / 关闭前要准确知道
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

    /// 关键：converter / outFormat 全部作为闭包捕获的**局部常量**交给音频线程，
    /// 实时回调里一个 self 的可变属性都不读——removeTap 不保证 block 已返回，
    /// 读了就会和 close() 并发读写同一引用（TSan 必报，线上表现为偶发崩溃）。
    func open(redirectTo device: AudioDeviceID?,
              deliver: @escaping (UnsafeBufferPointer<Float>) -> Void) throws -> MicFormat {
        let engine = self.engine ?? AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        // 选麦克风必须**赶在读格式和装 tap 之前**：inputNode 的格式是跟着当前设备走的
        if let device = device { try Self.select(device, on: input) }

        let hardware = Self.format(input.inputFormat(forBus: 0))
        let output = Self.format(input.outputFormat(forBus: 0))
        let format: MicFormat
        if let device = device {
            let nominal = InputDevices.nominalSampleRate(device)
            guard let rerouted = MicTapFormat.rerouted(hardware: hardware, output: output,
                                                       nominalRate: nominal) else {
                throw MicRerouteRejected(reason: "format mismatch hardware=\(Int(hardware.sampleRate)) "
                                         + "nominal=\(nominal.map { String(Int($0)) } ?? "?") "
                                         + "ch=\(hardware.channels)/\(output.channels)")
            }
            format = rerouted
        } else {
            guard let plain = MicTapFormat.systemDefault(hardware: hardware, output: output) else {
                Log.warn("Audio input has no usable format rate=\(Int(hardware.sampleRate)) ch=\(hardware.channels)")
                throw MTError(UserMessage.noMicrophone)
            }
            format = plain
        }

        guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                           channels: format.channels, interleaved: false),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                            channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            Log.warn("Audio setup failed: could not create the formats / converter "
                     + "rate=\(Int(format.sampleRate)) ch=\(format.channels)")
            throw MTError(UserMessage.recordingSetupFailed)
        }

        // 观察者要抢在启动之前装：蓝牙耳机就是在启动的那几秒里换的格式
        observe(engine)
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { pcm, _ in
            AVMicCapture.convert(pcm, converter: converter, outFormat: outFormat, deliver: deliver)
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

    /// 把 inputNode 钉到指定设备上，并回读确认真的换过去了
    private static func select(_ device: AudioDeviceID, on input: AVAudioInputNode) throws {
        guard let unit = input.audioUnit else { throw MicRerouteRejected(reason: "no audio unit") }
        var id = device
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                          kAudioUnitScope_Global, 0, &id, size)
        guard status == noErr else { throw MicRerouteRejected(reason: "select status=\(status)") }
        var actual = AudioDeviceID(kAudioObjectUnknown)
        let readBack = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                            kAudioUnitScope_Global, 0, &actual, &size)
        guard readBack == noErr, actual == device else {
            throw MicRerouteRejected(reason: "device did not switch status=\(readBack)")
        }
    }

    /// 音频线程：重采样成 16 kHz 单声道 Float32（识别要的格式）再交出去
    private static func convert(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter,
                                outFormat: AVAudioFormat,
                                deliver: (UnsafeBufferPointer<Float>) -> Void) {
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }

        var consumed = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        var error: NSError?
        let status = converter.convert(to: out, error: &error, withInputFrom: inputBlock)
        guard status != .error, error == nil, let channel = out.floatChannelData else { return }
        let n = Int(out.frameLength)
        guard n > 0 else { return }
        deliver(UnsafeBufferPointer(start: channel[0], count: n))
    }
}
