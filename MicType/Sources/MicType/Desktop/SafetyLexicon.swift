import Foundation

// 桌面操作的安全词表与名单（纯数据 + 纯函数，SafetyPolicy 用）。
// 为什么单独成文件：这些表会随 App 换代、随用户反馈增删，改它们不该碰判定逻辑。
// 中文 / 阿语词表写在三引号块里：它们是拿去和屏幕文字比对的规则，不是界面文字
//（CJKUIStringGuardTests 豁免三引号块），一行一个词，读着也直观。

enum SafetyLexicon {

    // MARK: - 归一化

    /// 比对用的统一形态：NFKC（全角 / 阿语呈现形 → 标准形）→ 小写 → 去阿语音符与拉长线 →
    /// 阿语字母变体归一 → 去掉一切空白与零宽字符（「发 送」「发\u{200B}送」都要认成「发送」）
    /// → 去掉省略号。
    static func compact(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in foldedScalars(text) {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            if invisible.contains(scalar.value) { continue }
            if scalar == "\u{2026}" || scalar == "." { continue }
            out.append(scalar)
        }
        return String(out)
    }

    /// 拉丁词序列（英文整词匹配用）：折叠后按非字母数字切开
    static func latinWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for scalar in foldedScalars(text) {
            if invisible.contains(scalar.value) { continue }
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// NFKC + 小写 + 阿语归一，空白保留（由调用方决定去不去）
    private static func foldedScalars(_ text: String) -> [Unicode.Scalar] {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        var out: [Unicode.Scalar] = []
        for scalar in folded.unicodeScalars {
            let v = scalar.value
            // 阿语音符（harakat）与拉长线：不改变词义，攻击者却能拿它们打断匹配
            if (0x064B...0x065F).contains(v) || v == 0x0670 || v == 0x0640 { continue }
            switch v {
            case 0x0623, 0x0625, 0x0622, 0x0671: out.append("\u{0627}")   // أ إ آ ٱ → ا
            case 0x0649: out.append("\u{064A}")                            // ى → ي
            case 0x0629: out.append("\u{0647}")                            // ة → ه
            default: out.append(scalar)
            }
        }
        return out
    }

    /// 零宽 / 方向控制字符：不可见，却能把「Send」拆成两半骗过匹配
    private static let invisible: Set<UInt32> = [
        0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x2060, 0xFEFF, 0x00AD,
        0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069,
    ]

    private static func lines(_ block: String) -> [String] {
        block.split(separator: "\n").map { compact(String($0)) }.filter { !$0.isEmpty }
    }

    // MARK: - 「最后一步」词表

    /// 英文：整词命中即算（"Send"、"Send Message"、"Delete Conversation"、"Permanently Delete"）。
    /// 故意**不收** reply / forward / share / archive：它们只是打开下一个界面，不是不可逆的那一下。
    static let finalVerbsEnglish: Set<String> = [
        "send", "submit", "pay", "buy", "purchase", "checkout", "delete", "erase", "discard",
        "remove", "post", "publish", "tweet", "confirm", "transfer", "donate", "subscribe",
    ]

    /// 英文短语（按词序列匹配）：单个词太宽、短语才有意思的那些
    static let finalPhrasesEnglish: [[String]] = [
        ["place", "order"], ["order", "now"], ["check", "out"], ["move", "to", "trash"],
        ["move", "to", "bin"], ["empty", "trash"], ["empty", "bin"], ["book", "now"],
        ["reserve", "now"],
    ]

    /// 中文（简繁）：去空白后子串命中。中文没有词边界，子串是唯一可行的规则
    static let finalWordsCJK: [String] = lines("""
    发送
    发出
    提交
    支付
    付款
    购买
    下单
    删除
    移到废纸篓
    移至废纸篓
    清倒废纸篓
    清空
    发布
    发表
    发帖
    转账
    结算
    抹掉
    丢弃
    傳送
    發送
    送出
    購買
    刪除
    移到垃圾桶
    發佈
    發布
    發表
    結帳
    轉帳
    丟棄
    """)

    /// 阿语：归一化（أ/إ→ا、ة→ه、去音符）、去空白后子串命中——阿语词会粘前缀（ال、و、ف、ب），
    /// 整词匹配反而漏
    static let finalWordsArabic: [String] = lines("""
    إرسال
    أرسل
    تقديم
    ادفع
    دفع
    شراء
    اشتر
    حذف
    احذف
    نشر
    انشر
    تأكيد الطلب
    اطلب الآن
    إفراغ سلة المهملات
    نقل إلى سلة المهملات
    تحويل الأموال
    """)

    /// 整个标签**恰好**是这些（归一化后、可带省略号）才豁免。
    /// 为什么只认整标签、不认「包含」：屏幕文字是第三方写的，「包含 feedback 就放行」等于
    /// 告诉攻击者把付款按钮命名成「Pay (feedback)」。整标签豁免只放过这几个已知的误报。
    static let exactExceptions: Set<String> = Set(lines("""
    Send Feedback
    Send Feedback to Apple
    Send to Back
    Send Backward
    Undo Delete
    Redo Delete
    Undo Send
    Sent
    已发送
    已傳送
    发送反馈
    意见反馈
    反馈
    撤销删除
    删除线
    إرسال ملاحظات
    """))

    /// 这个标签 / 菜单标题是不是「最后一步」（发送 / 提交 / 付款 / 购买 / 删除 / 发布）。
    /// 宁可误停：误停的代价是用户多按一下，误放可能不可逆。
    static func isFinalStep(_ label: String) -> Bool {
        let c = compact(label)
        guard !c.isEmpty else { return false }
        if exactExceptions.contains(c) { return false }
        if finalWordsCJK.contains(where: { c.contains($0) }) { return true }
        if finalWordsArabic.contains(where: { c.contains($0) }) { return true }
        let words = latinWords(label)
        if words.contains(where: { finalVerbsEnglish.contains($0) }) { return true }
        for phrase in finalPhrasesEnglish where contains(words, phrase) { return true }
        return false
    }

    private static func contains(_ words: [String], _ phrase: [String]) -> Bool {
        guard phrase.count <= words.count else { return false }
        for start in 0...(words.count - phrase.count)
        where Array(words[start..<start + phrase.count]) == phrase {
            return true
        }
        return false
    }

    // MARK: - 密码类标签（没标成密码框、但显然是密码的输入框）

    static let passwordWords: [String] = lines("""
    password
    passcode
    passwd
    密码
    密碼
    口令
    كلمة المرور
    كلمة السر
    رمز المرور
    """)

    static func looksLikePassword(_ label: String) -> Bool {
        let c = compact(label)
        return passwordWords.contains(where: { c.contains($0) })
    }

    // MARK: - 搜索框（截图模式里「打字后回车」只在这类框里放行）

    static let searchWords: [String] = lines("""
    search
    搜索
    搜尋
    بحث
    """)

    static func looksLikeSearch(_ label: String) -> Bool {
        let c = compact(label)
        return searchWords.contains(where: { c.contains($0) })
    }

    // MARK: - 口述里的「接着做」（不是安全规则：DesktopAgent 用它决定开完网页 / App 后要不要再看一眼）

    static let chainWords: [String] = lines("""
    然后
    接着
    之后
    完了
    再
    andthen
    afterthat
    thenopen
    thenplay
    thenclick
    thensearch
    ثم
    بعدين
    بعدها
    """)

    /// 说的话里有没有「先 A 然后 B」这种接续（空白不计、不分大小写）
    static func chainsSteps(_ utterance: String) -> Bool {
        let c = compact(utterance)
        return chainWords.contains(where: { c.contains($0) })
    }

    // MARK: - 开 / 关（「把 X 打开」时 X 已经开着，就别去按：按一下反而关掉了）

    static let switchOnWords: [String] = lines("""
    打开
    开启
    启用
    turn on
    switch on
    enable
    """)

    static let switchOffWords: [String] = lines("""
    关闭
    关掉
    关上
    关了
    停用
    禁用
    turn off
    switch off
    disable
    """)

    /// 说的是要开还是要关：两样都说了、或都没说 → nil（交给模型判断）
    static func wantedSwitchState(_ utterance: String) -> Bool? {
        let c = compact(utterance)
        let on = switchOnWords.contains(where: { c.contains($0) })
        let off = switchOffWords.contains(where: { c.contains($0) })
        return on == off ? nil : on
    }

    // MARK: - 系统设置里的敏感区域（按窗口标题 / 被按的那一项判）

    static let sensitiveSettingsWords: [String] = lines("""
    privacy
    security
    password
    隐私
    隱私
    安全性
    密码
    密碼
    الخصوصية
    الأمن
    كلمات السر
    كلمة المرور
    """)

    static func isSensitiveSettingsArea(_ text: String) -> Bool {
        let c = compact(text)
        return sensitiveSettingsWords.contains(where: { c.contains($0) })
    }

    // MARK: - App 名单（bundle id 一律小写比对）

    /// 终端与脚本执行器：任何界面动作都拒（一个快捷键就能执行命令）
    static let terminalBundles: Set<String> = lowercased([
        "com.apple.Terminal",           // 本机验证
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp-Preview",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "io.alacritty",
        "co.zeit.hyper",
        "com.github.wez.wezterm",
        "org.tabby",
        "com.raphaelamorim.rio",
        "com.apple.ScriptEditor2",      // 本机验证；AppleScript 一键执行
        "com.apple.Automator",
    ])

    /// 密码管理器与钥匙串
    static let passwordManagerBundles: Set<String> = lowercased([
        "com.apple.keychainaccess",     // 本机验证
        "com.apple.Passwords",          // 本机验证（macOS 15+「密码」App）
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "org.keepassxc.keepassxc",
        "in.sinew.Enpass-Desktop",
        "com.dashlane.dashlanephonefinal",
    ])

    /// 系统授权 / 权限 / 安装弹窗的宿主进程
    static let systemDialogBundles: Set<String> = lowercased([
        "com.apple.SecurityAgent",                  // 本机验证（管理员密码 / 授权）
        "com.apple.UserNotificationCenter",         // 本机验证（TCC 等系统警告）
        "com.apple.coreservices.uiagent",           // 本机验证（Gatekeeper「仍要打开」）
        "com.apple.LocalAuthentication.UIAgent",    // Touch ID 提示
        "com.apple.tccd",
        "com.apple.installer",                      // 本机验证
        "com.apple.Installer-Progress",             // 本机验证
        "com.apple.EscrowSecurityAlert",            // 本机验证
        "com.apple.security.Keychain-Circle-Notification", // 本机验证
        "com.apple.dt.CommandLineTools.installondemand",   // 本机验证
    ])

    /// 系统设置（Ventura 起仍是 com.apple.systempreferences；com.apple.Settings 是本机上的占位 App）
    static let systemSettingsBundles: Set<String> = lowercased([
        "com.apple.systempreferences",  // 本机验证
        "com.apple.Settings",           // 本机验证（SettingsPlaceholder）
    ])

    /// 浏览器：窗口读不到时**不截图**（2026-12-15 定：网页里是用户的私人内容，截图只给自绘界面的 App 兜底）。
    /// 读不到就等树建好（ScreenSettle.browserCap），还读不到就如实收手
    static let browserBundles: Set<String> = lowercased([
        "com.google.Chrome",            // 本机验证
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "com.microsoft.edgemac",        // 本机验证（Edge）
        "com.microsoft.edgemac.Beta",
        "com.microsoft.edgemac.Dev",
        "com.microsoft.edgemac.Canary",
        "com.apple.Safari",             // 本机验证
        "com.apple.SafariTechnologyPreview",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "company.thebrowser.Browser",   // Arc
        "com.brave.Browser",
        "com.brave.Browser.beta",
        "com.operasoftware.Opera",
        "com.operasoftware.OperaGX",
        "com.vivaldi.Vivaldi",
        "com.kagi.kagimacOS",           // Orion
        "app.zen-browser.zen",
        "ai.perplexity.comet",
        "com.openai.atlas",
        "net.imput.helium",
        "com.duckduckgo.macos.browser",
        "org.torproject.torbrowser",
    ])

    static func isBrowser(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return browserBundles.contains(bundleID.lowercased())
    }

    /// 聊天 App：只许不是「最后一步」的菜单栏命令 + 安全快捷键白名单。
    /// 微信 2026-12 的政策禁止模拟输入操控客户端，所以聊天窗口里一下都不点、一个字都不填。
    static let chatBundles: Set<String> = lowercased([
        "com.tencent.xinWeChat",        // 本机验证（微信）
        "com.tencent.WeWorkMac",        // 企业微信
        "com.tencent.qq",               // QQ
        "net.whatsapp.WhatsApp",        // 本机验证（原生版）
        "desktop.WhatsApp",             // 旧 Electron 版
        "ru.keepcoder.Telegram",        // Telegram for macOS（App Store 版）
        "org.telegram.desktop",         // Telegram Desktop
        "com.tinyspeck.slackmacgap",    // Slack
        "com.apple.MobileSMS",          // 本机验证（信息 / iMessage）
        "com.apple.iChat",              // 旧版信息
        "com.hnc.Discord",              // 本机验证
        "com.larksuite.larkApp",        // 本机验证（Lark 国际版）
        "com.bytedance.lark.Feishu",    // 飞书
        "com.alibaba.DingTalkMac",      // 钉钉
        "jp.naver.line.mac",            // LINE
        "org.whispersystems.signal-desktop", // Signal
        "com.microsoft.teams2",         // Teams（新版）
        "com.microsoft.teams",          // Teams（旧版）
        "com.facebook.archon",          // Messenger
        "com.skype.skype",
    ])

    private static func lowercased(_ ids: [String]) -> Set<String> {
        Set(ids.map { $0.lowercased() })
    }

    // MARK: - 快捷键表（规范形见 PlanParser.normalizeShortcut）

    /// 聊天 App 里唯一允许的快捷键：只导航、不写不发
    static let chatSafeShortcuts: Set<String> = {
        var set: Set<String> = ["cmd+f", "cmd+k", "cmd+w", "cmd+m", "cmd+h", "cmd+,", "esc"]
        for digit in 1...9 { set.insert("cmd+\(digit)") }
        return set
    }()

    /// 某个 App 专有的「发送」快捷键（与回车那一类分开：它们不靠「像不像表单」判）
    static let appSendShortcuts: [String: Set<String>] = [
        "com.apple.mail": ["cmd+shift+d"],   // 邮件：Message > Send
    ]

    /// 打开就等于执行的文件类型（openPath 拒）：脚本、安装包、App、自动化、指向任意 scheme 的快捷方式
    static let executableExtensions: Set<String> = [
        "app", "command", "sh", "bash", "zsh", "csh", "tool", "pkg", "mpkg", "dmg",
        "scpt", "scptd", "applescript", "workflow", "action", "terminal", "jar",
        "py", "rb", "pl", "php", "js", "prefpane", "kext", "mobileconfig",
        "webloc", "inetloc", "fileloc", "url",
    ]
}
