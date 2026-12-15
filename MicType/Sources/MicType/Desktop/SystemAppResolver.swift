import Foundation

/// 把用户说的 App 名（「微信」「Chrome」「访达」）解析成本机装着的某一个 App。纯函数。
enum SystemAppResolver {

    enum Resolution: Equatable {
        case found(SystemAppCandidate)
        /// 多个都像：把名字列给用户挑，不替他猜
        case ambiguous([String])
        case notFound
    }

    static let aliases: [String: [String]] = SystemAliasTables.lookup(SystemAliasTables.appAliasText)

    /// 说法里常带的尾巴（「微信 app」「Chrome 浏览器」），去掉再比
    private static let trailingNoise = (SystemAliasTables.lookup(SystemAliasTables.appNoiseText)["noise"] ?? [])
        .map(SystemText.normalize)
        .sorted { $0.count > $1.count }

    /// 先原样比，比不上再去掉「app / 应用」尾巴比——有的 App 名字本身就以 App 结尾
    static func queryVariants(_ spoken: String) -> [String] {
        var q = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.lowercased().hasSuffix(".app") { q = String(q.dropLast(4)) }
        let n = SystemText.normalize(q)
        guard !n.isEmpty else { return [] }
        for tail in trailingNoise where n.hasSuffix(tail) && n.count > tail.count {
            return [n, String(n.dropLast(tail.count))]
        }
        return [n]
    }

    static func resolve(_ spoken: String,
                        in apps: [SystemAppCandidate],
                        aliases: [String: [String]] = aliases) -> Resolution {
        let unique = dedupe(apps)
        var firstAmbiguous: Resolution?
        for query in queryVariants(spoken) {
            switch resolve(query: query, unique: unique, aliases: aliases) {
            case .found(let app): return .found(app)
            case .ambiguous(let names): firstAmbiguous = firstAmbiguous ?? .ambiguous(names)
            case .notFound: continue
            }
        }
        return firstAmbiguous ?? .notFound
    }

    private static func resolve(query: String,
                                unique: [SystemAppCandidate],
                                aliases: [String: [String]]) -> Resolution {

        // 1. 别名表：口语叫法直达 bundle id
        let aliasBundles = Set(aliases.compactMap { key, names in
            names.contains(where: { SystemText.normalize($0) == query }) ? key.lowercased() : nil
        })
        let byAlias = unique.filter { app in
            guard let id = app.bundleID?.lowercased() else { return false }
            return aliasBundles.contains(id)
        }
        if byAlias.count == 1 { return .found(byAlias[0]) }

        // 2. 名字完全相同
        let exact = unique.filter { $0.names.contains { SystemText.normalize($0) == query } }
        if let verdict = verdict(exact) { return verdict }

        // 3. 名字以说法开头（「Visual」→ Visual Studio Code），再退到包含
        guard SystemText.longEnoughForContains(query) else { return .notFound }
        let prefix = unique.filter { $0.names.contains { SystemText.normalize($0).hasPrefix(query) } }
        if let verdict = verdict(prefix) { return verdict }
        let contains = unique.filter { $0.names.contains { SystemText.normalize($0).contains(query) } }
        if let verdict = verdict(contains) { return verdict }
        return .notFound
    }

    private static func verdict(_ hits: [SystemAppCandidate]) -> Resolution? {
        switch hits.count {
        case 0: return nil
        case 1: return .found(hits[0])
        default: return .ambiguous(hits.map(displayName))
        }
    }

    /// 同一个 bundle 装了几份（/Applications 和 ~/Applications）只留一份：正在运行的优先，否则保留先出现的
    static func dedupe(_ apps: [SystemAppCandidate]) -> [SystemAppCandidate] {
        var out: [SystemAppCandidate] = []
        var index: [String: Int] = [:]
        for app in apps {
            let key = app.bundleID?.lowercased() ?? app.url.standardizedFileURL.path
            if let i = index[key] {
                if app.isRunning && !out[i].isRunning { out[i] = app }
            } else {
                index[key] = out.count
                out.append(app)
            }
        }
        return out
    }

    static func displayName(_ app: SystemAppCandidate) -> String {
        app.names.first ?? app.url.deletingPathExtension().lastPathComponent
    }

    // MARK: - 从 App 包里读名字（被真实目录扫描调用；读文件，但不改任何东西）

    /// 文件名、Info.plist 里的名字，加上英文和简体中文的本地化名。
    /// 为什么要读中文名：用户界面是英文时 FileManager.displayName 只给英文，
    /// 而用户说的常常是「备忘录」「访达」——这些名字就躺在包里的 InfoPlist.loctable / zh-Hans.lproj 里。
    static func names(forAppAt url: URL) -> [String] {
        var names: [String] = []
        func add(_ s: String?) {
            guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty, !names.contains(s) else { return }
            names.append(s)
        }
        add(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
        add(url.deletingPathExtension().lastPathComponent)
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        add(info?["CFBundleDisplayName"] as? String)
        add(info?["CFBundleName"] as? String)

        let resources = url.appendingPathComponent("Contents/Resources")
        if let table = NSDictionary(contentsOf: resources.appendingPathComponent("InfoPlist.loctable")) as? [String: Any] {
            for loc in ["en", "zh_CN", "zh-Hans", "zh_TW", "zh-Hant"] {
                let entry = table[loc] as? [String: Any]
                add(entry?["CFBundleDisplayName"] as? String)
                add(entry?["CFBundleName"] as? String)
            }
        }
        for loc in ["en", "zh-Hans", "zh_CN", "zh-Hant", "zh_TW"] {
            let strings = resources.appendingPathComponent("\(loc).lproj/InfoPlist.strings")
            if let dict = NSDictionary(contentsOf: strings) as? [String: Any] {
                add(dict["CFBundleDisplayName"] as? String)
                add(dict["CFBundleName"] as? String)
            }
        }
        return names
    }
}
