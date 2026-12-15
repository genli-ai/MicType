import Foundation

/// 交给 Claude 桌面版：拼「新对话 + 预填」链接。纯函数。
/// 实测（Claude 桌面版 19.x）：claude://claude.ai/new?q=… 打开新对话并预填，不会自动发送。
enum SystemClaudeLink {

    /// 预填文字上限（字符数）。为什么要卡：URL 太长时 LaunchServices / 浏览器会截断或直接拒绝，
    /// 截在半个百分号转义上还会让整条链接失效；这里先按字符截，保证编码后完整
    static let maxPromptCharacters = 4000

    struct Links: Equatable {
        var app: URL
        var web: URL
        var truncated: Bool
    }

    /// 查询值的安全字符：只留 RFC 3986 unreserved，其余（含 & = + # ? 空格 换行）全部编码
    private static let allowed: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return set
    }()

    static func links(prompt: String) -> Links? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let truncated = trimmed.count > maxPromptCharacters
        let text = truncated ? String(trimmed.prefix(maxPromptCharacters - 1)) + "…" : trimmed
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed),
              let app = URL(string: "claude://claude.ai/new?q=" + encoded),
              let web = URL(string: "https://claude.ai/new?q=" + encoded) else { return nil }
        return Links(app: app, web: web, truncated: truncated)
    }
}
