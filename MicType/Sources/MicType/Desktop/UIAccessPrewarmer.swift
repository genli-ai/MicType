import AppKit

// Chromium / Electron 的 App 默认不建辅助功能树（探针：只露出 3 个元素），要有人「开口要」才建，
// 而且第一次要好几秒（Chromium 源码里对开启请求有固定 2 秒的去抖，之后才开始建树）。
// 所以不能等按下热键再要——在 App 刚切到前台时就要一次，每个进程只要一次。
//
// 两个开关属性的取舍（2026-12-15 查一手源码）：
// - AXManualAccessibility：Electron 专用（shell/browser/mac/electron_application.mm）。Electron 收到它
//   只开自己的无障碍模式，**不调用 AppKit 的父类实现**，因此没有下面那条副作用。Chrome 不认它。
// - AXEnhancedUserInterface：VoiceOver 那一套用的属性，Chrome（chrome_browser_application_mac.mm）
//   只认这个。副作用：AppKit 对整个 App 打开「增强界面」，窗口管理工具（Magnet / Rectangle /
//   Hammerspoon 的公开 issue）用 AX 移动 / 缩放这个 App 的窗口时会出现动画、要试好几次才到位。
//   我们的「摆放窗口」动作也走 AX，碰到它要先临时关掉再摆（报告里提醒集成方）。
// 所以：Electron 只发 AXManualAccessibility；不是 Electron 的 Chromium 才发 AXEnhancedUserInterface。
// 都不撤销（开着才有用）；进程退出就随之消失。
// 另：Chrome 在辅助技术读 App 元素的 AXRole 时会自己开「基础模式」，所以判断前先读一次角色。

/// 预热要用到的系统能力（单测换成假的）
protocol UIPrewarmEnvironment: AnyObject {
    /// App 包里有没有 Chromium 内核（Frameworks 里某个 framework 带 chrome_100_percent.pak）
    func isChromiumFamily(bundleURL: URL) -> Bool
    /// App 元素上 AXManualAccessibility 是否可写（Electron 会声明可写）
    func supportsManualAccessibility(pid: pid_t) -> Bool
    /// 读一次 App 的角色（Chrome 借此开基础模式）
    func touchRole(pid: pid_t)
    /// 前台窗口里除红绿灯外的可操作元素数（浅读，有上限）；没窗口返回 nil
    func quickInteractiveCount(pid: pid_t) -> Int?
    func setAttribute(_ name: String, pid: pid_t) -> Bool
    func after(_ seconds: Double, _ block: @escaping () -> Void)
}

final class UIAccessPrewarmer {
    static let shared = UIAccessPrewarmer(environment: LivePrewarmEnvironment())

    enum OptIn: String, Equatable {
        case manualAccessibility = "AXManualAccessibility"
        case enhancedUserInterface = "AXEnhancedUserInterface"
    }

    enum Decision: Equatable {
        case skip(String)
        case send(OptIn)
    }

    /// 少于这么多可操作元素就算「树没建」（探针：没开时 3 个，开了几十到几百）
    static let collapsedThreshold = 8
    /// 读角色之后等多久再数（给 Chrome 的基础模式一点时间）
    static let settleDelay: Double = 0.5

    private let env: UIPrewarmEnvironment
    private let lock = NSLock()
    private var handled = Set<pid_t>()
    private var chromiumCache: [URL: Bool] = [:]

    init(environment: UIPrewarmEnvironment) {
        self.env = environment
    }

    /// 纯决策（单测钉住）
    static func decide(isSelf: Bool, chromiumFamily: Bool, manualSettable: Bool,
                       interactiveCount: Int?) -> Decision {
        if isSelf { return .skip("self") }
        if !chromiumFamily && !manualSettable { return .skip("not-chromium") }
        guard let n = interactiveCount else { return .skip("no-window") }
        // Electron：数得到东西就算树已开。Chrome 这类浏览器不能这么数：工具栏总有十来个按钮，
        // 网页内容却还是空的（2026-12-15 实测：冷启动的 Chrome 窗口 12 个元素、网页 0 个，一直不长）——
        // 所以浏览器每个进程一律发一次
        if manualSettable {
            return n >= collapsedThreshold ? .skip("tree-ready") : .send(.manualAccessibility)
        }
        return .send(.enhancedUserInterface)
    }

    /// 集成方在 NSWorkspace.didActivateApplicationNotification 里调（主线程调就行，活儿在后台做）
    func appDidActivate(_ app: NSRunningApplication) {
        guard let url = app.bundleURL else { return }
        requestOptIn(pid: app.processIdentifier, bundleID: app.bundleIdentifier ?? "", bundleURL: url)
    }

    /// 每个进程最多处理一次
    func requestOptIn(pid: pid_t, bundleID: String, bundleURL: URL) {
        guard pid != getpid() else { return }
        lock.lock()
        if handled.contains(pid) { lock.unlock(); return }
        handled.insert(pid)
        // 防止无限增长：进程号多了就清掉已经退出的
        if handled.count > 256 {
            handled = handled.filter { NSRunningApplication(processIdentifier: $0) != nil }
        }
        lock.unlock()

        UISnapshotReader.queue.async {
            let chromium = self.isChromium(bundleURL)
            let manual = chromium && self.env.supportsManualAccessibility(pid: pid)
            guard chromium else {
                Log.info("UIAccess prewarm bundle=\(bundleID) decision=skip reason=not-chromium")
                return
            }
            self.attempt(pid: pid, bundleID: bundleID, manual: manual, number: 1)
        }
    }

    /// 刚启动 / 刚被 openURL 叫到前台的 Chrome 头几百毫秒还没窗口、设属性回 cannotComplete——
    /// 以前只试一次，失败就算了（2026-12-15 用户真机：ok=false，之后 3.3 s 都读不到网页）。
    /// 现在每 retryStep 秒再试，直到设上（读回来是开着的）或 attempts 次用完（约 3 s）
    static let retryStep: Double = 0.3
    static let attempts = 10

    private func attempt(pid: pid_t, bundleID: String, manual: Bool, number: Int) {
        env.touchRole(pid: pid)
        env.after(Self.settleDelay) {
            let count = self.env.quickInteractiveCount(pid: pid)
            let decision = Self.decide(isSelf: false, chromiumFamily: true, manualSettable: manual,
                                       interactiveCount: count)
            let retry: (String) -> Void = { why in
                if number < Self.attempts {
                    self.env.after(Self.retryStep) {
                        self.attempt(pid: pid, bundleID: bundleID, manual: manual, number: number + 1)
                    }
                } else {
                    Log.info("UIAccess prewarm bundle=\(bundleID) decision=give-up reason=\(why) attempts=\(number)")
                    // 这次不算，下次切过来再试
                    self.forget(pid)
                }
            }
            switch decision {
            case .skip("no-window"):
                retry("no-window")
            case .skip(let why):
                Log.info("UIAccess prewarm bundle=\(bundleID) decision=skip reason=\(why) count=\(count ?? -1)"
                         + " attempt=\(number)")
            case .send(let attr):
                let ok = self.env.setAttribute(attr.rawValue, pid: pid)
                Log.info("UIAccess prewarm bundle=\(bundleID) decision=send attr=\(attr.rawValue)"
                         + " ok=\(ok) count=\(count ?? -1) attempt=\(number)")
                if !ok { retry("set-failed") }
            }
        }
    }

    private func forget(_ pid: pid_t) {
        lock.lock(); handled.remove(pid); lock.unlock()
    }

    private func isChromium(_ url: URL) -> Bool {
        lock.lock()
        if let cached = chromiumCache[url] { lock.unlock(); return cached }
        lock.unlock()
        let v = env.isChromiumFamily(bundleURL: url)
        lock.lock(); chromiumCache[url] = v; lock.unlock()
        return v
    }
}

final class LivePrewarmEnvironment: UIPrewarmEnvironment {
    private static let timeout: Float = 0.3

    func isChromiumFamily(bundleURL: URL) -> Bool {
        let fm = FileManager.default
        let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks")
        guard let names = try? fm.contentsOfDirectory(atPath: frameworks.path) else { return false }
        // 本机实测：Chrome / Edge / Electron / CEF / 各家改名的 Chromium 都带这个资源包，原生 App 没有
        return names.contains { name in
            name.hasSuffix(".framework") && fm.fileExists(
                atPath: frameworks.appendingPathComponent(name)
                    .appendingPathComponent("Versions/Current/Resources/chrome_100_percent.pak").path)
        }
    }

    private func appElement(_ pid: pid_t) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(el, Self.timeout)
        return el
    }

    func supportsManualAccessibility(pid: pid_t) -> Bool {
        var settable: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(appElement(pid), "AXManualAccessibility" as CFString, &settable)
        return err == .success && settable.boolValue
    }

    func touchRole(pid: pid_t) {
        var v: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(appElement(pid), kAXRoleAttribute as CFString, &v)
    }

    func quickInteractiveCount(pid: pid_t) -> Int? {
        let app = LiveAXApp(pid: pid, timeout: Self.timeout)
        guard app.focusedWindow() ?? app.mainWindow() ?? app.windows().first != nil else { return nil }
        var b = UISnapshotBudget()
        b.maxWindowNodes = 400
        b.windowTimeBudget = 0.08
        b.maxMenuNodes = 0
        var builder = UISnapshotBuilder()
        builder.budget = b
        let r = builder.build(app: app, bundleID: "", appName: "")
        return r.snapshot.windowUnreadable ? 0 : r.stats.elementsFound
    }

    /// 设上了没有，以读回来的值为准：2026-12-15 实测 Chrome 设 AXEnhancedUserInterface 回
    /// kAXErrorNotImplemented（-25208），可读回来已经是 1、树也照建——只看返回码会把成功当失败
    func setAttribute(_ name: String, pid: pid_t) -> Bool {
        let el = appElement(pid)
        if AXUIElementSetAttributeValue(el, name as CFString, kCFBooleanTrue) == .success { return true }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return false }
        return (v as? NSNumber)?.boolValue == true
    }

    func after(_ seconds: Double, _ block: @escaping () -> Void) {
        UISnapshotReader.queue.asyncAfter(deadline: .now() + seconds, execute: block)
    }
}
