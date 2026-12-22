import AudioToolbox
import CoreAudio
import Foundation
import IOKit

/// 一台可用的输入设备。**id 只在本次进程有效**（拔了再插就变），所以设置里存的永远是 uid——
/// UID 跨重启、跨拔插稳定，换机器时读不到就退回系统默认，不会把用户的选择悄悄改成别的麦克风。
struct InputDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

/// CoreAudio 输入设备枚举（路线图 P12）。
///
/// 为什么不用 AVCaptureDevice：AVFoundation 那套拿到的是"采集设备"，而 AVAudioEngine 的
/// inputNode 认的是 CoreAudio 的 AudioDeviceID。中间隔一层映射，UID 才是两边都认的东西，
/// 所以干脆全程走 CoreAudio，少一层可能对不上的转换。
///
/// 全部是只读查询 + 一个可注销的监听，任何一步失败都返回空/nil 由调用方兜底——
/// 麦克风列表查不出来，最坏也只是"只能用系统默认"，绝不能因此让录音起不来。
enum InputDevices {

    // MARK: 枚举

    /// 当前所有**带输入声道**的设备。扬声器、虚拟输出这类没有输入流的一律不列。
    static func list() -> [InputDevice] {
        var address = globalAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else {
            Log.warn("InputDevices: device list size query failed")
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        let status = AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids)
        guard status == noErr else {
            Log.warn("InputDevices: device list query failed status=\(status)")
            return []
        }
        return ids.prefix(count).compactMap { describe($0) }
    }

    /// 系统当前的默认输入设备 UID（"系统默认"那一项实际指向谁）
    static var defaultUID: String? {
        guard let id = defaultDeviceID else { return nil }
        return stringProperty(id, kAudioDevicePropertyDeviceUID)
    }

    /// UID → 本次进程的 AudioDeviceID。设备不在（拔了 / 换了机器）时返回 nil，调用方退回系统默认。
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        return list().first { $0.uid == uid }?.id
    }

    static var defaultDeviceID: AudioDeviceID? {
        var address = globalAddress(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                                &address, 0, nil, &size, &id)
        guard status == noErr, id != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return id
    }

    /// 传输类型（内建 / 蓝牙 / USB…）。查不到返回 nil，调用方一律按"拿不准"处理
    static func transportType(_ id: AudioDeviceID) -> UInt32? {
        var address = globalAddress(kAudioDevicePropertyTransportType)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    /// 设备自己报的采样率：换设备之后拿它和 inputNode 读到的硬件采样率对账（见 MicTapFormat）
    static func nominalSampleRate(_ id: AudioDeviceID) -> Double? {
        var address = globalAddress(kAudioDevicePropertyNominalSampleRate)
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              value > 0 else { return nil }
        return value
    }

    /// 内建麦克风：transport 是 BuiltIn 且真的有输入声道（Mac mini 的内建扬声器也是 BuiltIn）
    static var builtInInputID: AudioDeviceID? {
        list().first { transportType($0.id) == kAudioDeviceTransportTypeBuiltIn }?.id
    }

    /// 笔记本是不是合着盖（合盖时内建麦克风在硬件上就断开了）。台式机没有这个键，读不到算没合盖
    static var lidClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString,
                                                    kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (value as? Bool) ?? false
    }

    private static func describe(_ id: AudioDeviceID) -> InputDevice? {
        guard inputChannelCount(id) > 0 else { return nil }
        guard let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = stringProperty(id, kAudioObjectPropertyName) ?? uid
        return InputDevice(id: id, uid: uid, name: name)
    }

    /// 输入声道总数（0 = 这台设备只能放音，不该出现在麦克风列表里）
    private static func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        // AudioBufferList 是变长结构（尾部跟着 mNumberBuffers 个 AudioBuffer），
        // 只能按查询到的字节数裸分配，不能用 Swift 的定长值类型接
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ id: AudioDeviceID,
                                       _ selector: AudioObjectPropertySelector) -> String? {
        var address = globalAddress(selector)
        // CoreAudio 按 "Get" 规则返回 +1 的 CFStringRef：必须 takeRetainedValue，
        // 直接用 `var s: CFString` 接会每查一次漏一个字符串
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &ref) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let ref = ref else { return nil }
        let value = ref.takeRetainedValue() as String
        return value.isEmpty ? nil : value
    }

    private static func globalAddress(_ selector: AudioObjectPropertySelector)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    // MARK: 设备变化监听

    /// 设备列表 / 默认输入设备的变化监听。插拔 AirPods、接上声卡时设置里的下拉框要立刻跟上，
    /// 否则用户得关掉设置窗口再打开才看得到刚插上的麦克风。
    /// 持有它就一直生效，释放即注销（deinit 里 remove）——调用方只要把它存成一个属性。
    final class DeviceChangeObserver {
        private let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultInputDevice,
        ]
        private let block: AudioObjectPropertyListenerBlock

        /// handler 在主线程回调
        init(handler: @escaping () -> Void) {
            block = { _, _ in handler() }
            for selector in selectors {
                var address = InputDevices.globalAddress(selector)
                let status = AudioObjectAddPropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
                if status != noErr {
                    Log.warn("InputDevices: add listener failed selector=\(selector) status=\(status)")
                }
            }
        }

        deinit {
            for selector in selectors {
                var address = InputDevices.globalAddress(selector)
                AudioObjectRemovePropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
            }
        }
    }
}

// MARK: - 这一轮用哪只麦克风

/// 系统默认输入是蓝牙耳机时改用内建麦克风（用户 2026-12-22 拍板，不加开关）。
///
/// 证据：用户 Air 上 16 kHz 设备（蓝牙耳机）从按键到装好 tap 要 341–3183 ms，
/// 12-22 那 11 次几乎等长地卡在 3.1 s（系统切通话模式），同一台机器的 48 kHz 设备是 93–190 ms。
/// 开口的前三秒录不进去，比"内建麦克风离嘴远一点"糟得多。
struct MicRoute: Equatable {
    /// 要改用的设备；nil = 什么都不碰，跟随系统默认
    var redirectTo: AudioDeviceID?
    /// 实际在用的 / 系统默认的传输类型。**只进日志**，设备名与 UID 一律不记
    var inputName: String
    var defaultName: String
    var lidClosed = false

    var rerouted: Bool { redirectTo != nil }

    /// 改道走不通时退回系统默认
    var withoutRedirect: MicRoute {
        MicRoute(redirectTo: nil, inputName: defaultName, defaultName: defaultName, lidClosed: lidClosed)
    }

    /// 纯函数：改不改道。**拿不准一律用系统默认**——查不到传输类型、没有内建麦克风（Mac mini）、合着盖
    static func shouldUseBuiltIn(defaultTransport: UInt32?, hasBuiltInInput: Bool, lidClosed: Bool) -> Bool {
        guard let transport = defaultTransport, isBluetooth(transport) else { return false }
        return hasBuiltInInput && !lidClosed
    }

    static func isBluetooth(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// 传输类型在日志里的名字
    static func name(_ transport: UInt32?) -> String {
        guard let transport = transport else { return "unknown" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "builtin"
        case kAudioDeviceTransportTypeBluetooth: return "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "bluetoothle"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeAirPlay: return "airplay"
        case kAudioDeviceTransportTypeHDMI: return "hdmi"
        case kAudioDeviceTransportTypeDisplayPort: return "displayport"
        case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
        case kAudioDeviceTransportTypeUnknown: return "unknown"
        default: return "other"
        }
    }

    /// 查一遍系统现在的样子。CoreAudio 查询在蓝牙切换时也可能慢，**只在录音的后台队列上调**
    static func current() -> MicRoute {
        let defaultTransport = InputDevices.defaultDeviceID.flatMap { InputDevices.transportType($0) }
        let lidClosed = InputDevices.lidClosed
        var route = MicRoute(redirectTo: nil, inputName: name(defaultTransport),
                             defaultName: name(defaultTransport), lidClosed: lidClosed)
        // 指定过麦克风的（5.0.0 起恒为空）仍然优先；设备不在就照系统默认走
        let uid = Settings.shared.inputDeviceUID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !uid.isEmpty {
            if let device = InputDevices.deviceID(forUID: uid) {
                route.redirectTo = device
                route.inputName = name(InputDevices.transportType(device))
            } else {
                Log.warn("Preferred input device not connected — using system default")
            }
            return route
        }
        // 设备列表只在默认是蓝牙时才枚举：平时每次按键都查一遍没必要
        guard let transport = defaultTransport, isBluetooth(transport) else { return route }
        let builtIn = InputDevices.builtInInputID
        if shouldUseBuiltIn(defaultTransport: transport, hasBuiltInInput: builtIn != nil,
                            lidClosed: lidClosed) {
            route.redirectTo = builtIn
            route.inputName = name(kAudioDeviceTransportTypeBuiltIn)
        }
        return route
    }
}
