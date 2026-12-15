import AppKit

// 读前台 App 界面的入口（异步、不碰主线程），以及一份快照对应的「会话」：
// ref 只在产生它的那份快照里有效，会话手里攥着这些 ref 背后的活句柄。

/// 一份快照的活句柄。新快照一建，旧会话立刻作废（它的 ref 全部失效）
final class UIAccessSession {
    let generation: Int
    let pid: pid_t
    let bundleID: String
    let app: UIAXApp
    let snapshot: UISnapshot
    let stats: UISnapshotStats
    private let records: [String: UIElementRecord]

    private let lock = NSLock()
    private var _invalidated = false

    init(generation: Int, pid: pid_t, bundleID: String, app: UIAXApp,
         capture: UISnapshotCaptureResult) {
        self.generation = generation
        self.pid = pid
        self.bundleID = bundleID
        self.app = app
        self.snapshot = capture.snapshot
        self.stats = capture.stats
        var map: [String: UIElementRecord] = [:]
        for r in capture.records { map[r.info.ref] = r }
        self.records = map
    }

    var isValid: Bool {
        lock.lock(); defer { lock.unlock() }
        return !_invalidated
    }

    func invalidate() {
        lock.lock(); _invalidated = true; lock.unlock()
    }

    func record(for ref: String) -> UIElementRecord? { records[ref] }

    /// 给规划模型的文字
    var promptText: String { UISnapshotText.serialize(snapshot, stats: stats) }
}

enum UISnapshotFailure: Equatable {
    case noAccessibility
    case noFrontmostApp
    /// 前台是 MicType 自己（设置窗口开着）：不读自己
    case frontmostIsSelf
}

/// 读界面的入口。所有 AX 调用都在一条串行后台队列上（与执行器共用，保证「读完再动手」的顺序）
final class UISnapshotReader {
    static let shared = UISnapshotReader()

    /// 读界面与执行动作共用的串行队列
    static let queue = DispatchQueue(label: "mictype.uiaccess", qos: .userInitiated)
    /// 读界面时每次 IPC 的超时：挂住的 App 最多拖这么久一步，墙钟预算会在下一步截停
    static let readTimeout: Float = 0.2

    var budget = UISnapshotBudget()

    private let lock = NSLock()
    private var generation = 0
    private weak var current: UIAccessSession?

    /// 读当前前台 App（或指定的 App）。completion 在主线程回调。
    /// target 由集成方在按下热键时记下来传进来更稳：那一刻的前台才是用户说话时看着的 App。
    func capture(target: NSRunningApplication? = nil,
                 completion: @escaping (Result<UIAccessSession, UISnapshotFailureError>) -> Void) {
        guard Permissions.isAccessibilityTrusted else {
            DispatchQueue.main.async { completion(.failure(.init(.noAccessibility))) }
            return
        }
        guard let app = target ?? NSWorkspace.shared.frontmostApplication else {
            DispatchQueue.main.async { completion(.failure(.init(.noFrontmostApp))) }
            return
        }
        guard app.processIdentifier != getpid() else {
            DispatchQueue.main.async { completion(.failure(.init(.frontmostIsSelf))) }
            return
        }
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier ?? ""
        let name = app.localizedName ?? bundleID
        let bundleURL = app.bundleURL
        let budget = self.budget
        Self.queue.async {
            let axApp = LiveAXApp(pid: pid, timeout: Self.readTimeout)
            let session = self.makeSession(app: axApp, pid: pid, bundleID: bundleID, appName: name, budget: budget)
            // Chromium / Electron 没开树：这次来不及了，但顺手让预热器补一下，下次就能读
            // 浏览器窗口读得到工具栏、网页内容却是空的：同样是树没开（预热器每个进程只做一次，多叫无妨）
            let webEmpty = SafetyLexicon.isBrowser(bundleID) && session.snapshot.webElementCount == 0
            if session.snapshot.windowUnreadable || webEmpty, let bundleURL {
                UIAccessPrewarmer.shared.requestOptIn(pid: pid, bundleID: bundleID, bundleURL: bundleURL)
            }
            DispatchQueue.main.async { completion(.success(session)) }
        }
    }

    /// 同步版本（在调用线程上读）。给单测和后台脚本用；主线程别调
    func makeSession(app: UIAXApp, pid: pid_t, bundleID: String, appName: String,
                     budget: UISnapshotBudget? = nil) -> UIAccessSession {
        var builder = UISnapshotBuilder()
        builder.budget = budget ?? self.budget
        let t0 = DispatchTime.now()
        let result = builder.build(app: app, bundleID: bundleID, appName: appName)

        lock.lock()
        generation += 1
        let session = UIAccessSession(generation: generation, pid: pid, bundleID: bundleID,
                                      app: app, capture: result)
        current?.invalidate()
        current = session
        lock.unlock()

        let s = result.stats
        // 只记数量和耗时：名字、值、窗口标题一个都不进日志
        Log.info("UIAccess snapshot bundle=\(bundleID) elements=\(result.snapshot.elements.count)"
                 + " found=\(s.elementsFound) menu=\(result.snapshot.menuItems.count)"
                 + " nodes=\(s.nodesVisited)+\(s.menuNodesVisited)"
                 + " ms=\(Log.ms(since: t0)) (win=\(s.windowMS) menu=\(s.menuMS))"
                 + " truncated=\(s.truncation.rawValue) menuTruncated=\(s.menuTruncated)"
                 + " unreadable=\(result.snapshot.windowUnreadable)")
        return session
    }
}

/// Result 需要 Error；包一层，保留可比较的原因
struct UISnapshotFailureError: Error, Equatable {
    let reason: UISnapshotFailure
    init(_ reason: UISnapshotFailure) { self.reason = reason }

    /// 悬浮窗上的一句话
    var message: String {
        switch reason {
        case .noAccessibility: return tr("需要辅助功能权限", "Accessibility permission needed")
        case .noFrontmostApp: return tr("没找到前台的 App", "No app in front")
        case .frontmostIsSelf: return tr("先切到要操作的 App", "Switch to the app first")
        }
    }
}
