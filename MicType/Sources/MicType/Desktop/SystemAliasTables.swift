import Foundation

// 系统动作用到的中英文名字表。
// 为什么写成三引号文本表：这些中文是「拿去和用户说的话比对的词」，不是界面文案；
// 写成普通字面量会被 CJKUIStringGuardTests 当成漏了 tr() 的界面字符串。
// 三引号块在守卫里是豁免的（和发给模型的 prompt 同一类），也比 unicode 转义好读。
// 格式：每行用 | 分隔，第一列是键，其余是别名；# 开头是注释行。

enum SystemAliasTables {

    /// 应用别名：bundle id | 别名…（显示名、中文本地化名会从 App 包里自动读，这里只补口语叫法）
    static let appAliasText = """
    com.tencent.xinWeChat | 微信 | wechat | weixin
    com.tencent.WeWorkMac | 企业微信 | wecom | wework
    com.tencent.qq | qq
    com.tencent.meeting | 腾讯会议 | tencent meeting | voov
    com.alibaba.DingTalkMac | 钉钉 | dingtalk
    com.larksuite.larkApp | 飞书 | lark | feishu | larksuite
    com.electron.lark | 飞书 | feishu
    com.google.Chrome | chrome | 谷歌浏览器 | 谷歌 | google chrome
    com.microsoft.edgemac | edge | 微软浏览器
    com.apple.Safari | safari | safari浏览器
    com.apple.finder | finder | 访达 | 文件管理器
    com.apple.Notes | 备忘录 | notes | apple notes
    com.apple.reminders | 提醒事项 | 提醒 | reminders
    com.apple.iCal | 日历 | calendar
    com.apple.mail | 邮件 | mail | apple mail
    com.apple.MobileSMS | 信息 | 短信 | messages | imessage
    com.apple.Music | 音乐 | apple music | music | itunes
    com.apple.Photos | 照片 | 相册 | photos
    com.apple.Preview | 预览 | preview
    com.apple.TextEdit | 文本编辑 | textedit
    com.apple.calculator | 计算器 | calculator
    com.apple.AppStore | 应用商店 | app store | appstore
    com.apple.systempreferences | 系统设置 | 系统偏好设置 | 设置 | system settings | system preferences | settings
    com.apple.Terminal | 终端 | terminal
    com.apple.ActivityMonitor | 活动监视器 | activity monitor
    com.apple.FaceTime | facetime
    com.netease.163music | 网易云 | 网易云音乐 | netease | netease music | cloud music
    com.spotify.client | spotify
    com.microsoft.VSCode | vscode | vs code | visual studio code
    com.microsoft.Word | word | 微软word
    com.microsoft.Excel | excel
    com.microsoft.Powerpoint | powerpoint | ppt
    us.zoom.xos | zoom
    com.anthropic.claudefordesktop | claude
    notion.id | notion
    md.obsidian | obsidian
    com.tinyspeck.slackmacgap | slack
    """

    /// 系统设置页：URL 尾巴（x-apple.systempreferences: 之后的部分）| 别名…
    /// 尾巴取自本机 /System/Library/ExtensionKit/Extensions/*.appex 的 CFBundleIdentifier
    ///（且 allowsXAppleSystemPreferencesURLScheme = true）；隐私子页用旧 prefPane id + 锚点
    static let settingsPaneText = """
    com.apple.BluetoothSettings | 蓝牙 | bluetooth
    com.apple.wifi-settings-extension | wifi | wi-fi | 无线 | 无线网 | 无线网络 | 无线局域网
    com.apple.Network-Settings.extension | 网络 | network
    com.apple.Sound-Settings.extension | 声音 | 音量 | sound | audio
    com.apple.Displays-Settings.extension | 显示器 | 显示 | 屏幕 | displays | display | monitor
    com.apple.Notifications-Settings.extension | 通知 | notifications | notification
    com.apple.Focus-Settings.extension | 专注模式 | 专注 | 勿扰 | 勿扰模式 | focus | do not disturb
    com.apple.Battery-Settings.extension | 电池 | 电源 | 节能 | battery | energy | power
    com.apple.Keyboard-Settings.extension | 键盘 | keyboard
    com.apple.Trackpad-Settings.extension | 触控板 | trackpad
    com.apple.Mouse-Settings.extension | 鼠标 | mouse
    com.apple.systempreferences.GeneralSettings | 通用 | general
    com.apple.Appearance-Settings.extension | 外观 | 深色模式 | 浅色模式 | appearance | dark mode | light mode
    com.apple.settings.PrivacySecurity.extension | 隐私与安全性 | 隐私与安全 | 隐私 | 安全性 | privacy and security | privacy | security
    com.apple.Siri-Settings.extension | siri | apple intelligence与siri | apple intelligence
    com.apple.Desktop-Settings.extension | 桌面与程序坞 | 程序坞 | 台前调度 | desktop and dock | dock | stage manager
    com.apple.Wallpaper-Settings.extension | 墙纸 | 壁纸 | 桌面背景 | wallpaper | background
    com.apple.Accessibility-Settings.extension | 辅助功能 | 无障碍 | accessibility
    com.apple.Users-Groups-Settings.extension | 用户与群组 | 用户 | 账户 | users and groups | users
    com.apple.Passwords-Settings.extension | 密码 | passwords | password
    com.apple.Internet-Accounts-Settings.extension | 互联网账户 | 网络账户 | 邮件账户 | internet accounts
    com.apple.Software-Update-Settings.extension | 软件更新 | 系统更新 | 更新 | software update | update
    com.apple.settings.Storage | 储存空间 | 存储空间 | 存储 | 磁盘空间 | storage | disk space
    com.apple.Date-Time-Settings.extension | 日期与时间 | 时间 | 日期 | date and time | time
    com.apple.Localization-Settings.extension | 语言与地区 | 语言 | 地区 | language and region | language | region
    com.apple.Sharing-Settings.extension | 共享 | sharing
    com.apple.Print-Scan-Settings.extension | 打印机与扫描仪 | 打印机 | 扫描仪 | printers and scanners | printers | printer
    com.apple.Lock-Screen-Settings.extension | 锁定屏幕 | 锁屏 | lock screen
    com.apple.Touch-ID-Settings.extension | 触控id与密码 | 触控id | 指纹 | touch id
    com.apple.ControlCenter-Settings.extension | 控制中心 | 菜单栏 | control center | menu bar
    com.apple.Screen-Time-Settings.extension | 屏幕使用时间 | screen time
    com.apple.preference.security?Privacy_Accessibility | 辅助功能权限 | 辅助功能授权 | accessibility permission | accessibility privacy
    com.apple.preference.security?Privacy_FilesAndFolders | 文件与文件夹 | 文件和文件夹权限 | files and folders
    com.apple.preference.security?Privacy_Automation | 自动化 | 自动化权限 | automation
    com.apple.preference.security?Privacy_Microphone | 麦克风权限 | 麦克风 | microphone
    com.apple.preference.security?Privacy_AllFiles | 完全磁盘访问 | 完全磁盘访问权限 | full disk access
    """

    /// 设置页说法里不影响「是哪一页」的词，比对前剥掉
    static let settingsNoiseText = """
    noise | 系统设置 | 偏好设置 | 设置 | settings | setting | preferences | pane | page | 页面 | 面板 | 系统 | system | the | open | 打开
    """

    /// App 名说法里的尾巴（「微信 app」「Chrome 浏览器」）
    static let appNoiseText = """
    noise | app | application | 应用 | 软件 | 程序
    """

    /// 常用文件夹：键 | 别名…（键见 SystemPathQuery.KnownFolder）
    static let knownFolderText = """
    downloads | 下载 | 下载项 | downloads | download
    desktop | 桌面 | desktop
    documents | 文稿 | 文档 | documents | document | docs
    applications | 应用程序 | 应用 | applications | apps
    pictures | 图片 | 照片文件夹 | pictures | photos folder
    movies | 影片 | 视频 | 电影 | movies | videos
    music | 音乐 | music
    home | 个人 | 主目录 | 个人文件夹 | 家目录 | 用户目录 | home | home folder
    """

    /// 文件夹说法里的修饰词（「打开我的下载文件夹」）
    static let folderNoiseText = """
    noise | 打开 | 我的 | 文件夹 | 目录 | 里面 | open | my | the | folder | directory
    """

    /// 描述式文件查找里认的词：键 | 说法…
    static let pathQueryWordText = """
    time.today | 今天 | 今日 | today
    time.yesterday | 昨天 | 昨日 | yesterday
    time.week | 这周 | 本周 | 这个星期 | 这礼拜 | this week | past week | last few days | 这几天
    recency | 最近 | 最新 | 刚才 | 刚刚 | 刚下载 | 最后一个 | latest | newest | recent | most recent | last
    scope.downloads | 下载的 | 下载 | 下下来的 | downloaded | download | downloads
    scope.desktop | 桌面上的 | 桌面 | desktop
    scope.documents | 文稿里的 | 文档里的 | documents
    type.pdf | pdf
    type.word | word | docx | doc | word文档
    type.excel | excel | xlsx | xls | 表格 | spreadsheet
    type.ppt | ppt | pptx | powerpoint | keynote | 幻灯片 | 演示文稿 | slides | deck
    type.image | 图片 | 照片 | image | picture | photo | png | jpg | jpeg
    type.screenshot | 截图 | 截屏 | screenshot | screen shot
    type.video | 视频 | 录屏 | video | movie | mp4 | mov
    type.audio | 音频 | 录音 | audio | recording | mp3 | m4a
    type.zip | 压缩包 | zip | archive
    type.text | 文本 | txt | text file | markdown | md
    """

    /// 内置扬声器的说法：用户说这些词时切到内置输出
    static let builtInSpeakerText = """
    builtin | 扬声器 | 内置扬声器 | 内置 | 电脑 | 电脑扬声器 | 本机 | 外放 | 喇叭 | mac | macbook | built-in | builtin | internal | speakers | speaker | computer
    """

    /// 播放器：键 | 说法…
    static let playerText = """
    music | 音乐 | apple music | music | itunes | 苹果音乐
    netease | 网易云 | 网易云音乐 | 网易 | netease | netease music | cloud music | netease cloud music
    spotify | spotify | 声破天
    """

    /// 网易云音乐菜单栏标题（英文界面已实测；中文标题取自 App 包 zh-Hans 的 MainMenu.nib / Localizable.strings）
    static let neteaseMenuText = """
    menu | Controls | 控制
    play | Play | 播放
    pause | Pause | 暂停
    toggle | Play/Pause | 播放/暂停
    next | Next | 下一首 | 下一个 | 下一曲
    previous | Previous | 上一首 | 上一个 | 上一曲
    """

    // MARK: - 解析

    /// 把表解析成「键 → 别名」，保留表内顺序
    static func parse(_ text: String) -> [(key: String, aliases: [String])] {
        var rows: [(key: String, aliases: [String])] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let cols = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let key = cols.first, !key.isEmpty else { continue }
            rows.append((key, Array(cols.dropFirst()).filter { !$0.isEmpty }))
        }
        return rows
    }

    static func lookup(_ text: String) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for row in parse(text) { out[row.key, default: []] += row.aliases }
        return out
    }
}

/// 名字比对用的归一化：忽略大小写 / 全半角 / 变音符，去掉空白和标点。
/// 「Gen’s AirPods Pro」→「gensairpodspro」，「Wi-Fi」→「wifi」
enum SystemText {
    static func normalize(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                               locale: Locale(identifier: "en_US_POSIX"))
        var out = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
            out.append(scalar)
        }
        return String(out)
    }

    /// 悬浮窗只有一行，名字过长时截断
    static func clip(_ s: String, _ limit: Int) -> String {
        guard s.count > limit, limit > 1 else { return s }
        return String(s.prefix(limit - 1)) + "…"
    }

    /// 至少两个字符才允许做「包含」匹配；纯 ASCII 要三个，免得 "a" 这种噪音命中一片
    static func longEnoughForContains(_ normalized: String) -> Bool {
        let isASCII = normalized.unicodeScalars.allSatisfy { $0.isASCII }
        return normalized.count >= (isASCII ? 3 : 2)
    }
}
