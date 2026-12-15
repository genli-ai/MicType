import Foundation

/// openPath 的「想清楚要开什么」那一半。纯函数。
enum SystemPathQuery {

    enum KnownFolder: String, CaseIterable, Equatable {
        case downloads, desktop, documents, applications, pictures, movies, music, home

        func url(home: URL) -> URL {
            switch self {
            case .downloads: return home.appendingPathComponent("Downloads", isDirectory: true)
            case .desktop: return home.appendingPathComponent("Desktop", isDirectory: true)
            case .documents: return home.appendingPathComponent("Documents", isDirectory: true)
            case .applications: return URL(fileURLWithPath: "/Applications", isDirectory: true)
            case .pictures: return home.appendingPathComponent("Pictures", isDirectory: true)
            case .movies: return home.appendingPathComponent("Movies", isDirectory: true)
            case .music: return home.appendingPathComponent("Music", isDirectory: true)
            case .home: return home
            }
        }
    }

    enum FileKind: String, Equatable {
        case pdf, word, excel, ppt, image, screenshot, video, audio, zip, text
    }

    enum TimeWindow: Equatable {
        case today, yesterday, pastWeek
    }

    struct SearchSpec: Equatable {
        var kinds: [FileKind] = []
        var scope: KnownFolder?
        var time: TimeWindow?
        var wantsLatest = false
        /// 拉丁字母的名字关键词（中文说法没法可靠切词，不拿来当文件名条件）
        var nameTerms: [String] = []

        /// 够不够「有把握地挑最新那一个」：至少说清了要什么（类型 / 名字），
        /// 或者同时说了在哪、什么时候
        var isConfident: Bool {
            !kinds.isEmpty || !nameTerms.isEmpty || (scope != nil && time != nil)
        }
    }

    enum Plan: Equatable {
        /// 绝对路径（~ 已展开）
        case path(String)
        case folder(KnownFolder)
        case search(SearchSpec)
        /// 描述太含糊，挑不出一个
        case tooVague
    }

    // MARK: - 分类

    static func classify(_ query: String, home: URL) -> Plan {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") { return .path((trimmed as NSString).standardizingPath) }
        if trimmed == "~" { return .path(home.path) }
        if trimmed.hasPrefix("~/") {
            return .path(home.appendingPathComponent(String(trimmed.dropFirst(2))).standardizedFileURL.path)
        }
        if let folder = knownFolder(trimmed) { return .folder(folder) }
        let spec = searchSpec(trimmed)
        return spec.isConfident ? .search(spec) : .tooVague
    }

    private static let folderTable = SystemAliasTables.parse(SystemAliasTables.knownFolderText)
    private static let folderNoise = (SystemAliasTables.lookup(SystemAliasTables.folderNoiseText)["noise"] ?? [])
        .map(SystemText.normalize).sorted { $0.count > $1.count }

    static func knownFolder(_ query: String) -> KnownFolder? {
        var n = SystemText.normalize(query)
        // 反复剥前后的「打开 / 我的 / 文件夹」直到剥不动；每剥一层都先比一次，
        // 免得「主目录」被剥成「主」
        var changed = true
        while true {
            if let hit = folderMatch(n) { return hit }
            guard changed else { return nil }
            changed = false
            for w in folderNoise where !w.isEmpty && n.count > w.count {
                if n.hasPrefix(w) { n = String(n.dropFirst(w.count)); changed = true; break }
                if n.hasSuffix(w) { n = String(n.dropLast(w.count)); changed = true; break }
            }
        }
    }

    private static func folderMatch(_ n: String) -> KnownFolder? {
        for row in folderTable where row.aliases.contains(where: { SystemText.normalize($0) == n }) {
            return KnownFolder(rawValue: row.key)
        }
        return nil
    }

    private static let wordTable = SystemAliasTables.parse(SystemAliasTables.pathQueryWordText)
    private static let stopwords: Set<String> = [
        "the", "a", "an", "my", "file", "files", "open", "that", "this", "from", "which", "what", "i", "me",
        "was", "were", "ago", "on", "in", "of", "with", "called", "named", "folder", "one", "it", "and",
        "for", "to", "please", "show", "find", "just", "got", "get", "had", "have", "you", "someone", "sent",
    ]

    static func searchSpec(_ query: String) -> SearchSpec {
        let lower = query.lowercased()
        let tokens = asciiTokens(lower)
        let phrase = " " + tokens.joined(separator: " ") + " "
        var consumed = Set<String>()

        func says(_ alias: String) -> Bool {
            let a = alias.lowercased()
            if a.unicodeScalars.allSatisfy({ $0.isASCII }) {
                // 拉丁字母按整词比，免得「documents」里的「doc」被当成 Word
                let words = asciiTokens(a)
                guard !words.isEmpty, phrase.contains(" " + words.joined(separator: " ") + " ") else { return false }
                consumed.formUnion(words)
                return true
            }
            return lower.contains(a)
        }

        var spec = SearchSpec()
        for row in wordTable where row.aliases.contains(where: says) {
            let key = row.key
            if key.hasPrefix("type."), let kind = FileKind(rawValue: String(key.dropFirst(5))) {
                if !spec.kinds.contains(kind) { spec.kinds.append(kind) }
            } else if key.hasPrefix("scope."), spec.scope == nil {
                spec.scope = KnownFolder(rawValue: String(key.dropFirst(6)))
            } else if key == "time.today", spec.time == nil {
                spec.time = .today
            } else if key == "time.yesterday" {
                spec.time = .yesterday
            } else if key == "time.week", spec.time == nil {
                spec.time = .pastWeek
            } else if key == "recency" {
                spec.wantsLatest = true
            }
        }
        // 截图本身就是图片，两个都命中时只留更窄的那个
        if spec.kinds.contains(.screenshot) { spec.kinds.removeAll { $0 == .image } }
        spec.nameTerms = tokens.filter { $0.count >= 3 && !stopwords.contains($0) && !consumed.contains($0) }
        return spec
    }

    private static func asciiTokens(_ s: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in s.unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    // MARK: - Spotlight 查询串

    /// 下载文件夹按「加入时间」比，别处按内容修改时间——下载的文件修改时间常常是服务器上的旧时间
    static func spotlightQuery(_ spec: SearchSpec, now: Date, calendar: Calendar = .current) -> String {
        var clauses: [String] = []
        let kindClauses = spec.kinds.map(kindClause)
        if !kindClauses.isEmpty { clauses.append("(" + kindClauses.joined(separator: " || ") + ")") }
        for term in spec.nameTerms {
            clauses.append("kMDItemFSName == \"*\(spotlightEscape(term))*\"cd")
        }
        if let window = spec.time {
            let attr = spec.scope == .downloads ? "kMDItemDateAdded" : "kMDItemFSContentChangeDate"
            let (from, to) = range(window, now: now, calendar: calendar)
            clauses.append("\(attr) >= $time.iso(\(iso(from)))")
            if let to { clauses.append("\(attr) < $time.iso(\(iso(to)))") }
        }
        // 什么都没给时也不能是空串（mdfind 会报错）；isConfident 已经挡住了这种情况
        if clauses.isEmpty { clauses.append("kMDItemFSName == \"*\"") }
        return clauses.joined(separator: " && ")
    }

    private static func kindClause(_ kind: FileKind) -> String {
        func ext(_ list: [String]) -> String {
            "(" + list.map { "kMDItemFSName == \"*.\($0)\"c" }.joined(separator: " || ") + ")"
        }
        switch kind {
        case .pdf: return "kMDItemContentTypeTree == \"com.adobe.pdf\""
        case .word: return ext(["doc", "docx", "pages"])
        case .excel: return ext(["xls", "xlsx", "csv", "numbers"])
        case .ppt: return ext(["ppt", "pptx", "key"])
        case .image: return "kMDItemContentTypeTree == \"public.image\""
        case .screenshot: return "kMDItemIsScreenCapture == 1"
        case .video: return "kMDItemContentTypeTree == \"public.movie\""
        case .audio: return "kMDItemContentTypeTree == \"public.audio\""
        case .zip: return ext(["zip", "rar", "7z", "tar", "gz"])
        case .text: return ext(["txt", "md", "rtf"])
        }
    }

    /// 名字关键词只剩字母数字（asciiTokens 已保证），这里再兜一层：引号、反斜杠、通配符一律去掉
    static func spotlightEscape(_ s: String) -> String {
        String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
            .map(Character.init))
    }

    static func range(_ window: TimeWindow, now: Date, calendar: Calendar) -> (Date, Date?) {
        let startOfToday = calendar.startOfDay(for: now)
        switch window {
        case .today: return (startOfToday, nil)
        case .yesterday:
            return (calendar.date(byAdding: .day, value: -1, to: startOfToday)!, startOfToday)
        case .pastWeek: return (calendar.date(byAdding: .day, value: -7, to: now)!, nil)
        }
    }

    private static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }

    // MARK: - 不许开的东西

    enum Refusal: Equatable {
        /// .app 走 openApp
        case isApp
        /// 脚本、安装包、可执行文件
        case runnable
    }

    /// 打开这些等于「运行」：脚本、安装器、磁盘映像、自动化、配置描述文件……一律不开
    static let refusedExtensions: Set<String> = [
        "command", "sh", "bash", "zsh", "fish", "csh", "tcsh", "ksh", "tool",
        "scpt", "scptd", "applescript", "workflow", "action", "shortcut",
        "pkg", "mpkg", "dmg", "iso", "terminal", "prefpane", "mobileconfig", "kext", "plugin", "bundle",
        "jar", "exe", "msi", "bin", "run", "py", "rb", "pl", "php", "jnlp",
        "webloc", "inetloc", "fileloc", "url", "osax", "qlgenerator", "saver",
    ]

    static func refusal(path: String, info: SystemFileInfo?) -> Refusal? {
        let ext = (path as NSString).pathExtension.lowercased()
        if ext == "app" { return .isApp }
        if refusedExtensions.contains(ext) { return .runnable }
        guard let info else { return nil }
        // 目录形式的包（不在扩展名单里的也算）：Finder 打开它就是运行
        if info.isPackage { return .runnable }
        // 带执行位的普通文件（没有扩展名的命令行程序）
        if !info.isDirectory && info.isExecutable { return .runnable }
        return nil
    }
}
