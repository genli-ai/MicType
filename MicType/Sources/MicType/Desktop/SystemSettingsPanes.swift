import Foundation

/// 用户说的设置页名字 → System Settings 深链。纯函数。
enum SystemSettingsPanes {

    struct Pane: Equatable {
        /// x-apple.systempreferences: 之后的部分
        var target: String
        var aliases: [String]
        var url: URL { URL(string: SystemSettingsPanes.scheme + target)! }
    }

    static let scheme = "x-apple.systempreferences:"

    static let table: [Pane] = SystemAliasTables.parse(SystemAliasTables.settingsPaneText)
        .map { Pane(target: $0.key, aliases: $0.aliases) }

    /// 说法里的「设置 / 偏好 / 页面」之类不影响是哪一页，先剥掉
    private static let noise = (SystemAliasTables.lookup(SystemAliasTables.settingsNoiseText)["noise"] ?? [])
        .map(SystemText.normalize)
        .sorted { $0.count > $1.count }

    static func normalizedQuery(_ spoken: String) -> String {
        var n = SystemText.normalize(spoken.replacingOccurrences(of: "&", with: "and"))
        for word in noise where !word.isEmpty && n != word {
            // 只剥前后缀，免得把「声音设置」里的词根也挖掉
            if n.hasSuffix(word), n.count > word.count { n = String(n.dropLast(word.count)) }
            if n.hasPrefix(word), n.count > word.count { n = String(n.dropFirst(word.count)) }
        }
        return n
    }

    /// nil = 不认识，调用方打开设置首页并如实说
    static func lookup(_ spoken: String) -> Pane? {
        let query = normalizedQuery(spoken)
        guard !query.isEmpty else { return nil }
        // 完全相同优先；其次「说法包含别名」里最长的那个（「蓝牙耳机设置」→ 蓝牙）
        if let exact = table.first(where: { $0.aliases.contains { alias(of: $0) == query } }) {
            return exact
        }
        var best: (pane: Pane, length: Int)?
        for pane in table {
            for a in pane.aliases {
                let n = alias(of: a)
                guard SystemText.longEnoughForContains(n), query.contains(n) else { continue }
                if n.count > (best?.length ?? 0) { best = (pane, n.count) }
            }
        }
        return best?.pane
    }

    private static func alias(of s: String) -> String {
        SystemText.normalize(s.replacingOccurrences(of: "&", with: "and"))
    }
}
