import AppKit
import ApplicationServices
import CoreAudio
import EventKit

/// SystemEffects 的真实实现。只在 SystemActions 的后台队列里调用；
/// 需要主线程的 AppKit 读取（屏幕、前台 App）用 onMain 同步取一下。
final class SystemLiveEffects: SystemEffects {

    var now: Date { Date() }
    var homeDirectory: URL { FileManager.default.homeDirectoryForCurrentUser }

    private func onMain<T>(_ body: () -> T) -> T {
        Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
    }

    // MARK: - 应用

    private let catalogLock = NSLock()
    private var cachedCatalog: (date: Date, apps: [SystemAppCandidate])?

    /// 扫一遍装着的 App。读 Info.plist 和本地化表要几十到上百毫秒，所以缓存 60 秒
    func appCatalog() -> [SystemAppCandidate] {
        let running = onMain {
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .compactMap { $0.bundleURL?.standardizedFileURL }
        }
        catalogLock.lock()
        if let cached = cachedCatalog, Date().timeIntervalSince(cached.date) < 60 {
            catalogLock.unlock()
            return mark(cached.apps, running: running)
        }
        catalogLock.unlock()

        let fm = FileManager.default
        let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications",
                    "/System/Applications/Utilities", homeDirectory.appendingPathComponent("Applications").path]
        var urls: [URL] = []
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: dir, isDirectory: true),
                                                          includingPropertiesForKeys: nil) else { continue }
            urls += items.filter { $0.pathExtension == "app" }
        }
        // 访达不在上面几个目录里
        urls.append(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))
        let known = Set(urls.map { $0.standardizedFileURL.path })
        urls += running.filter { !known.contains($0.path) && $0.pathExtension == "app" }

        let apps = urls.map { url -> SystemAppCandidate in
            let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
            return SystemAppCandidate(bundleID: info?["CFBundleIdentifier"] as? String,
                                      url: url,
                                      names: SystemAppResolver.names(forAppAt: url))
        }
        catalogLock.lock()
        cachedCatalog = (Date(), apps)
        catalogLock.unlock()
        return mark(apps, running: running)
    }

    private func mark(_ apps: [SystemAppCandidate], running: [URL]) -> [SystemAppCandidate] {
        let set = Set(running.map(\.path))
        return apps.map { var a = $0; a.isRunning = set.contains($0.url.standardizedFileURL.path); return a }
    }

    /// openApplication 对已在运行的 App 会发 reopen，效果等同点 Dock 图标（最小化的窗口会回来）；
    /// NSRunningApplication.activate 不会，所以这里不用它
    func openApplication(at url: URL) -> Bool {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let done = DispatchSemaphore(value: 0)
        let box = SystemResultBox(false)
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            box.value = (error == nil)
            done.signal()
        }
        // 冷启动大 App 可能超过 10 秒；超时时它多半还在启动，按成功算
        if done.wait(timeout: .now() + 10) == .timedOut { return true }
        return box.value
    }

    func runningBundleIDs() -> [String] {
        onMain { NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier) }
    }

    func frontmostBundleID() -> String? {
        onMain { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
    }

    // MARK: - URL 与文件

    func openURL(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    func hasHandler(for url: URL) -> Bool {
        NSWorkspace.shared.urlForApplication(toOpen: url) != nil
    }

    func fileInfo(atPath path: String) -> SystemFileInfo? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        let url = URL(fileURLWithPath: path)
        let isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
        return SystemFileInfo(isDirectory: isDir.boolValue,
                              isPackage: isPackage,
                              isExecutable: FileManager.default.isExecutableFile(atPath: path))
    }

    /// 用 mdfind 而不是 NSMetadataQuery：后者要跑在有 RunLoop 的线程上，
    /// 子进程则可以直接设超时、超时就杀掉
    func spotlight(query: String, scope: URL) -> [SystemSpotlightHit]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["-onlyin", scope.path, query]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard p.terminationReason == .exit, p.terminationStatus == 0 else { return nil }
        let paths = String(decoding: data, as: UTF8.self).split(separator: "\n").prefix(5000)
        return paths.map { sub -> SystemSpotlightHit in
            let path = String(sub)
            let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.addedToDirectoryDateKey,
                                                                                  .contentModificationDateKey])
            // 「最近的」= 最后一次进入这个文件夹或被改动，取两者里晚的那个
            let date = [values?.addedToDirectoryDate, values?.contentModificationDate].compactMap { $0 }.max()
            return SystemSpotlightHit(path: path, date: date ?? .distantPast)
        }
    }

    // MARK: - 窗口

    func screens() -> [SystemScreenGeometry] {
        onMain { NSScreen.screens.map { SystemScreenGeometry(frame: $0.frame, visibleFrame: $0.visibleFrame) } }
    }

    func focusedWindow() -> SystemFocusedWindow {
        guard AXIsProcessTrusted() else { return .noPermission }
        guard let front = onMain({ NSWorkspace.shared.frontmostApplication }) else { return .noWindow }
        if front.processIdentifier == getpid() { return .ownApp }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        // 卡死的 App 会一直按住调用线程（见 SelectionReader 的注释），给它 1 秒
        AXUIElementSetMessagingTimeout(app, 1.0)
        guard let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute) else {
            return .noWindow
        }
        var fs: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fs) == .success,
           (fs as? Bool) == true {
            return .fullScreen
        }
        guard let origin: CGPoint = axValue(window, kAXPositionAttribute, .cgPoint, CGPoint.zero),
              let size: CGSize = axValue(window, kAXSizeAttribute, .cgSize, CGSize.zero) else { return .noWindow }
        return .window(frame: CGRect(origin: origin, size: size), token: window)
    }

    func setWindowFrame(_ frame: CGRect, token: AnyObject) -> Bool {
        guard CFGetTypeID(token as CFTypeRef) == AXUIElementGetTypeID() else { return false }
        let window = token as! AXUIElement
        var size = frame.size
        var origin = frame.origin
        guard let sizeValue = AXValueCreate(.cgSize, &size), let posValue = AXValueCreate(.cgPoint, &origin) else { return false }
        // 先改大小、再挪位置、再改一次大小：跨屏时窗口会被旧屏的尺寸夹住，第二次才是真尺寸
        _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        let moved = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posValue)
        let sized = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        return moved == .success && sized == .success
    }

    private func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, attribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func axValue<T>(_ element: AXUIElement, _ attribute: String, _ type: AXValueType, _ initial: T) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var out = initial
        guard AXValueGetValue(v as! AXValue, type, &out) else { return nil }
        return out
    }

    // MARK: - 音频

    func isOutputtingAudio(bundleID: String) -> Bool? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var listAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &listAddress, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &listAddress, 0, nil, &size, &ids) == noErr else { return nil }
        let pids = Set(onMain { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) }
            .map(\.processIdentifier))
        let prefix = bundleID.lowercased()
        for id in ids {
            var pidAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                        mElement: kAudioObjectPropertyElementMain)
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            let pidOK = AudioObjectGetPropertyData(id, &pidAddress, 0, nil, &pidSize, &pid) == noErr
            var mine = pidOK && pids.contains(pid)
            if !mine {
                // 辅助进程（渲染 / 音频子进程）：bundle ID 以主 App 的为前缀
                var bidAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                            mScope: kAudioObjectPropertyScopeGlobal,
                                                            mElement: kAudioObjectPropertyElementMain)
                var bid: Unmanaged<CFString>?
                var bidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                if AudioObjectGetPropertyData(id, &bidAddress, 0, nil, &bidSize, &bid) == noErr,
                   let value = bid?.takeRetainedValue() as String? {
                    mine = value.lowercased().hasPrefix(prefix)
                }
            }
            guard mine else { continue }
            var runAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                        mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(id, &runAddress, 0, nil, &runSize, &running) == noErr, running != 0 {
                return true
            }
        }
        return false
    }

    func sleep(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    func outputDevices() -> [SystemAudioDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard hasOutputStreams(id), !isHidden(id), let name = deviceName(id) else { return nil }
            return SystemAudioDevice(id: id, name: name, isBuiltIn: transportType(id) == kAudioDeviceTransportTypeBuiltIn)
        }
    }

    func defaultOutputDeviceID() -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
        return id
    }

    func setDefaultOutputDevice(_ id: UInt32) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(id)
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, size, &device) == noErr
    }

    private func hasOutputStreams(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                              mScope: kAudioObjectPropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    private func isHidden(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyIsHidden,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var hidden: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &hidden) == noErr && hidden != 0
    }

    private func transportType(_ id: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return value
    }

    /// CoreAudio 按 Get 规则返回 +1 的 CFString，必须 takeRetainedValue（同 InputDevices.swift）
    private func deviceName(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    // MARK: - AppleScript

    private let scriptQueue = DispatchQueue(label: "mictype.system-actions.applescript", qos: .userInitiated)
    private let scriptLock = NSLock()
    private var scriptInFlight = false

    /// NSAppleScript 是同步的，第一次控制某个 App 时会停在系统的「自动化」授权弹窗上，
    /// App 卡死时也会一直等。所以放到专用串行队列里跑、调用方只等 timeout 秒；
    /// 超时的那条继续在后台等，期间新的脚本直接回 busy，不排在它后面越积越多
    func runAppleScript(_ source: String, timeout: TimeInterval) -> SystemScriptResult {
        scriptLock.lock()
        if scriptInFlight { scriptLock.unlock(); return .busy }
        scriptInFlight = true
        scriptLock.unlock()

        let done = DispatchSemaphore(value: 0)
        let box = SystemResultBox<SystemScriptResult>(.timedOut)
        scriptQueue.async { [weak self] in
            var error: NSDictionary?
            let output = NSAppleScript(source: source)?.executeAndReturnError(&error)
            if let error {
                box.value = .error(code: (error[NSAppleScript.errorNumber] as? Int) ?? -1)
            } else {
                box.value = .ok(output?.stringValue)
            }
            self?.scriptLock.lock()
            self?.scriptInFlight = false
            self?.scriptLock.unlock()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut { return .timedOut }
        return box.value
    }

    // MARK: - 菜单栏（AX）

    private func menuItems(bundleID: String, menuTitles: [String]) -> [AXUIElement]? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 1.0)
        guard let bar = element(ax, kAXMenuBarAttribute) else { return nil }
        let wanted = Set(menuTitles.map(SystemText.normalize))
        guard let barItem = children(bar).first(where: { wanted.contains(SystemText.normalize(title($0))) }),
              let menu = children(barItem).first else { return nil }
        return children(menu)
    }

    func menuItemTitles(bundleID: String, menuTitles: [String]) -> [String]? {
        menuItems(bundleID: bundleID, menuTitles: menuTitles)?.map(title).filter { !$0.isEmpty }
    }

    func pressMenuItem(bundleID: String, menuTitles: [String], itemTitle: String) -> SystemMenuPressResult {
        guard AXIsProcessTrusted() else { return .noPermission }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else { return .appNotRunning }
        guard let item = menuItems(bundleID: bundleID, menuTitles: menuTitles)?
            .first(where: { title($0) == itemTitle }) else { return .itemNotFound }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success ? .pressed : .itemNotFound
    }

    private func children(_ e: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &value) == .success,
              let list = value as? [AXUIElement] else { return [] }
        return list
    }

    private func title(_ e: AXUIElement) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &value) == .success else { return "" }
        return (value as? String) ?? ""
    }

    // MARK: - EventKit

    /// 第一次用时请求完全访问（macOS 14+ 的新接口）。弹窗要等用户点，最多等 2 分钟
    private func ensureAccess(_ type: EKEntityType, store: EKEventStore) -> Bool {
        let status = EKEventStore.authorizationStatus(for: type)
        switch status {
        case .fullAccess:
            return true
        case .writeOnly:
            // 只写权限足够新建日程；提醒事项没有只写这一档
            return type == .event
        case .notDetermined:
            let done = DispatchSemaphore(value: 0)
            let granted = SystemResultBox(false)
            let handler: EKEventStoreRequestAccessCompletionHandler = { ok, _ in
                granted.value = ok
                done.signal()
            }
            if type == .event {
                store.requestFullAccessToEvents(completion: handler)
            } else {
                store.requestFullAccessToReminders(completion: handler)
            }
            _ = done.wait(timeout: .now() + 120)
            return granted.value
        default:
            return false
        }
    }

    func saveReminder(_ plan: SystemReminderPlan) -> SystemEventSaveResult {
        let store = EKEventStore()
        guard ensureAccess(.reminder, store: store) else { return .denied }
        guard let list = store.defaultCalendarForNewReminders() else { return .noDefaultList }
        let reminder = EKReminder(eventStore: store)
        reminder.title = plan.title
        reminder.calendar = list
        reminder.dueDateComponents = plan.due
        if let alarm = plan.alarmDate { reminder.addAlarm(EKAlarm(absoluteDate: alarm)) }
        do {
            try store.save(reminder, commit: true)
            return .saved
        } catch {
            return .failed
        }
    }

    func saveEvent(_ plan: SystemEventPlan) -> SystemEventSaveResult {
        let store = EKEventStore()
        guard ensureAccess(.event, store: store) else { return .denied }
        guard let calendar = store.defaultCalendarForNewEvents else { return .noDefaultList }
        let event = EKEvent(eventStore: store)
        event.title = plan.title
        event.calendar = calendar
        event.startDate = plan.start
        event.endDate = plan.end
        event.isAllDay = plan.isAllDay
        do {
            try store.save(event, span: .thisEvent, commit: true)
            return .saved
        } catch {
            return .failed
        }
    }
}

/// 跨线程回传一个值（配合信号量使用，信号量保证先写后读）
private final class SystemResultBox<T> {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}
