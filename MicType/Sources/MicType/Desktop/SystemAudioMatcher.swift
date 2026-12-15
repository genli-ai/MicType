import Foundation

/// 用户说的设备名 → 一个输出设备。纯函数。
enum SystemAudioMatcher {

    enum Match: Equatable {
        case found(SystemAudioDevice)
        case ambiguous([String])
        case notFound
    }

    static let builtInWords: [String] = (SystemAliasTables.lookup(SystemAliasTables.builtInSpeakerText)["builtin"] ?? [])
        .map(SystemText.normalize)

    static func match(_ spoken: String, devices: [SystemAudioDevice]) -> Match {
        let q = SystemText.normalize(spoken)
        guard !q.isEmpty, !devices.isEmpty else { return .notFound }

        // 1. 名字完全一样（「MacBook Air Speakers」这种念全名的）
        let exact = devices.filter { SystemText.normalize($0.name) == q }
        if let m = verdict(exact) { return m }

        // 2. 设备名包含说法（「AirPods」→「Gen’s AirPods Pro」），或说法包含设备名
        if SystemText.longEnoughForContains(q) {
            let contains = devices.filter { SystemText.normalize($0.name).contains(q) }
            if let m = verdict(contains) { return m }
            let reverse = devices.filter {
                let n = SystemText.normalize($0.name)
                return SystemText.longEnoughForContains(n) && q.contains(n)
            }
            if let m = verdict(reverse) { return m }
        }

        // 2b. 中英混说（「LG 显示器」→「LG Monitor」，2026-12-15 实机）：说法里的英文词
        //     与设备名的某个英文词整词相同，且只命中一台。通用词（monitor / speakers…）不算
        let spokenWords = Set(latinWords(spoken))
        if !spokenWords.isEmpty {
            let hits = devices.filter { !spokenWords.isDisjoint(with: latinWords($0.name)) }
            if hits.count == 1 { return .found(hits[0]) }
        }

        // 3. 「扬声器 / 电脑 / built-in」→ 内置输出
        if builtInWords.contains(where: { !$0.isEmpty && (q == $0 || q.contains($0)) }) {
            let builtIn = devices.filter(\.isBuiltIn)
            // 内置有多个（耳机孔 + 扬声器）时，名字里带 speaker 的优先
            if builtIn.count > 1, let speaker = builtIn.first(where: { $0.name.lowercased().contains("speaker") }) {
                return .found(speaker)
            }
            if let first = builtIn.first { return .found(first) }
        }
        return .notFound
    }

    private static let genericWords: Set<String> = [
        "speaker", "speakers", "monitor", "display", "audio", "output", "device", "sound",
        "headphones", "headphone", "the", "my", "to",
    ]

    /// 名字里的英文 / 数字词（≥ 2 个字符，小写，去掉通用词）
    static func latinWords(_ s: String) -> [String] {
        let folded = s.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                               locale: Locale(identifier: "en_US_POSIX"))
        var words: [String] = []
        var current = ""
        for scalar in folded.unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if scalar == "'" || scalar == "’" {
                continue   // Gen’s → gens
            } else {
                if current.count >= 2, !genericWords.contains(current) { words.append(current) }
                current = ""
            }
        }
        if current.count >= 2, !genericWords.contains(current) { words.append(current) }
        return words
    }

    private static func verdict(_ hits: [SystemAudioDevice]) -> Match? {
        switch hits.count {
        case 0: return nil
        case 1: return .found(hits[0])
        default: return .ambiguous(hits.map(\.name))
        }
    }
}
