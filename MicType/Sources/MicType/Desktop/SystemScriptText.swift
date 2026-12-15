import Foundation

/// 拼 AppleScript 源码与 Notes 的 HTML 正文。纯函数。
/// 用户说的话一律当不可信文本：只能出现在字符串字面量里，永远不拼进语句。
enum SystemScriptText {

    /// 一段文字 → 一个 AppleScript 字符串表达式（含两端引号）。
    /// 换行拆成 `& linefeed &`，其余控制字符丢掉——字面量里不允许出现任何能「跳出引号」的东西
    static func literal(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let parts = normalized.components(separatedBy: "\n").map { line -> String in
            var out = ""
            for scalar in line.unicodeScalars {
                switch scalar {
                case "\\": out += "\\\\"
                case "\"": out += "\\\""
                case "\t": out += "\\t"
                default:
                    if scalar.value < 0x20 || scalar.value == 0x7F { continue }
                    // 行分隔符 / 段分隔符也当控制字符处理
                    if scalar.value == 0x2028 || scalar.value == 0x2029 { continue }
                    out.unicodeScalars.append(scalar)
                }
            }
            return "\"" + out + "\""
        }
        return parts.joined(separator: " & linefeed & ")
    }

    /// Notes 的 body 是 HTML：先转义，再把换行变成 <br>
    static func notesHTML(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let escaped = normalized
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return escaped.replacingOccurrences(of: "\n", with: "<br>")
    }

    // MARK: - 脚本

    static let musicBundleID = "com.apple.Music"
    static let notesBundleID = "com.apple.Notes"

    /// 新建一条备忘录（只建，不发不删不改别的）
    static func newNote(title: String?, body: String) -> String {
        var props = ["body:" + literal(notesHTML(body))]
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            props.insert("name:" + literal(title), at: 0)
        }
        return """
        tell application id "\(notesBundleID)"
            with timeout of 15 seconds
                make new note with properties {\(props.joined(separator: ", "))}
            end timeout
        end tell
        return "ok"
        """
    }

    /// 在 Music 本地资料库里搜，播放第一首；返回曲名，没搜到返回空串
    static func playSong(query: String) -> String {
        """
        tell application id "\(musicBundleID)"
            with timeout of 15 seconds
                set hits to (search library playlist 1 for \(literal(query)))
                if hits is {} then return ""
                set t to item 1 of hits
                play t
                return name of t
            end timeout
        end tell
        """
    }

    /// Music / Spotify 的播放控制。动词来自固定表，不含用户文字
    static func mediaCommand(bundleID: String, verb: String) -> String {
        """
        tell application id "\(bundleID)"
            with timeout of 8 seconds
                \(verb)
            end timeout
        end tell
        return "ok"
        """
    }

    /// 读播放状态但不启动 App：先问 System Events 它在不在跑，不在就直接回 stopped
    static func playerState(bundleID: String) -> String {
        """
        if application id "\(bundleID)" is not running then return "stopped"
        tell application id "\(bundleID)"
            with timeout of 3 seconds
                return (player state as text)
            end timeout
        end tell
        """
    }

    // MARK: - 错误码

    enum ScriptFailure: Equatable {
        /// -1743：用户没在「自动化」里允许 MicType 控制这个 App
        case notAuthorized
        /// -600 / -609：App 没在运行 / 连接断了
        case appNotRunning
        /// -1712：Apple Event 超时
        case timedOut
        case other(Int)
    }

    static func failure(forCode code: Int) -> ScriptFailure {
        switch code {
        case -1743: return .notAuthorized
        case -600, -609: return .appNotRunning
        case -1712: return .timedOut
        default: return .other(code)
        }
    }
}
