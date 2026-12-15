import AppKit

/// 记住最近一个成为前台的「别的 App」（不是 MicType 自己），给 mictype://operate 用。
/// **强引用**：激活通知里的 NSRunningApplication 没有别人持有，weak 存会立刻变 nil（2026-12-15 真机）
final class ExternalAppMemory {
    private(set) var app: NSRunningApplication?
    private let ownPID: pid_t

    init(ownPID: pid_t = ProcessInfo.processInfo.processIdentifier) {
        self.ownPID = ownPID
    }

    /// nil 或 MicType 自己：不覆盖已记住的那个
    func note(_ candidate: NSRunningApplication?) {
        guard let candidate, candidate.processIdentifier != ownPID else { return }
        app = candidate
    }
}
