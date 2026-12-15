import Carbon.HIToolbox
import CoreGraphics

// 快捷键字符串（"cmd+t"、"cmd+shift+n"、"ctrl+tab"、"cmd+left"）→ 修饰键 + 一个键。
// 解析结果公开给安全校验看（它要知道是不是 cmd+q、cmd+delete 这类）。

struct UIShortcut: Equatable {
    enum Modifier: String, CaseIterable, Comparable {
        case control, option, shift, command
        static func < (l: Modifier, r: Modifier) -> Bool {
            allCases.firstIndex(of: l)! < allCases.firstIndex(of: r)!
        }
    }

    let modifiers: Set<Modifier>
    /// 规范化的键名，如 "t"、"tab"、"left"、"f5"、","
    let key: String
    let keyCode: CGKeyCode

    /// 规范写法，如 "cmd+shift+n"（安全校验 / 日志用；不含任何用户内容）
    var canonical: String {
        let short: [Modifier: String] = [.control: "ctrl", .option: "opt", .shift: "shift", .command: "cmd"]
        return (modifiers.sorted().map { short[$0]! } + [key]).joined(separator: "+")
    }

    var cgFlags: CGEventFlags {
        var f: CGEventFlags = []
        if modifiers.contains(.command) { f.insert(.maskCommand) }
        if modifiers.contains(.shift) { f.insert(.maskShift) }
        if modifiers.contains(.option) { f.insert(.maskAlternate) }
        if modifiers.contains(.control) { f.insert(.maskControl) }
        // 方向键 / 翻页 / F 键在系统里自带这两个标志，不带的话有些 App 不认 cmd+left
        if Self.functionKeys.contains(key) { f.insert(.maskSecondaryFn) }
        if Self.arrowKeys.contains(key) { f.insert(.maskNumericPad); f.insert(.maskSecondaryFn) }
        return f
    }

    private static let modifierAliases: [String: Modifier] = [
        "cmd": .command, "command": .command, "⌘": .command, "meta": .command, "super": .command,
        "shift": .shift, "⇧": .shift,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option,
        "ctrl": .control, "control": .control, "⌃": .control,
    ]

    private static let arrowKeys: Set<String> = ["left", "right", "up", "down"]
    private static let functionKeys: Set<String> = [
        "home", "end", "pageup", "pagedown", "forwarddelete",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
    ]

    /// 不带修饰键也允许按的键（导航 / 功能键）。字母、数字、标点单按等于打字，那是 setValue 的事
    private static let standaloneKeys: Set<String> = arrowKeys.union(functionKeys)
        .union(["tab", "space", "escape", "return", "delete"])

    /// 键名 → 虚拟键码（kVK_ANSI_* 是物理键位，非 QWERTY 布局下见报告里的风险说明）
    static let keyCodes: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
        "tab": kVK_Tab, "space": kVK_Space, "escape": kVK_Escape, "return": kVK_Return,
        "delete": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
    ]

    private static let keyAliases: [String: String] = [
        "esc": "escape", "enter": "return", "backspace": "delete",
        "spacebar": "space", "pgup": "pageup", "pgdn": "pagedown", "pgdown": "pagedown",
        "leftarrow": "left", "rightarrow": "right", "uparrow": "up", "downarrow": "down",
        "←": "left", "→": "right", "↑": "up", "↓": "down",
        "comma": ",", "period": ".", "slash": "/", "minus": "-", "plus": "=", "equals": "=",
        "backtick": "`", "grave": "`", "semicolon": ";", "quote": "'", "backslash": "\\",
        "leftbracket": "[", "rightbracket": "]",
    ]

    /// 解析失败返回 nil：空串、未知词、多于一个主键、只有修饰键、修饰键重复、单按字母等
    static func parse(_ raw: String) -> UIShortcut? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty, s.count <= 40 else { return nil }
        // 分隔符只认 "+"；"cmd++" 这种写法里第二个 + 是主键 "="（同一个物理键），不做猜测，直接拒
        let parts = s.split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.contains(where: \.isEmpty) else { return nil }

        var mods = Set<Modifier>()
        var key: String? = nil
        for p in parts {
            if let m = modifierAliases[p] {
                guard !mods.contains(m) else { return nil }
                mods.insert(m)
                continue
            }
            let k = keyAliases[p] ?? p
            guard keyCodes[k] != nil, key == nil else { return nil }
            key = k
        }
        guard let key, let code = keyCodes[key] else { return nil }
        // 不带 cmd / ctrl / opt 的字母数字标点 = 打字，不是快捷键
        let strongMods = mods.subtracting([.shift])
        if strongMods.isEmpty && !standaloneKeys.contains(key) { return nil }
        return UIShortcut(modifiers: mods, key: key, keyCode: CGKeyCode(code))
    }
}
