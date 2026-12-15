import Foundation

// 桌面操作（按住左 Option）的共用类型。三块实现共用这一份：
//   系统动作（SystemActions）· 界面读取与操作（UIAccess）· 规划与安全（Planner / SafetyPolicy）
// 这里只有数据定义，不含任何行为，方便各块单测。改动这份文件必须三块一起改。

/// 模型规划出来、由本机执行的一步
enum DesktopAction: Equatable {
    // —— 系统动作（不需要读界面）——
    /// 打开或切到一个 App。name 是用户说的名字（「微信」「Chrome」），由执行方解析成 bundle
    case openApp(name: String)
    /// 打开网址（http / https）
    case openURL(String)
    /// 打开文件或文件夹。query 可以是绝对路径、「~/Downloads」，或「下载文件夹」「昨天下载的 PDF」这类描述
    case openPath(query: String)
    /// 打开系统设置的某一页。pane 是用户说的名字（「蓝牙」「显示器」）
    case openSettings(pane: String)
    /// 摆放前台窗口
    case window(WindowPlacement)
    /// 切换声音输出设备。name 是用户说的名字（「AirPods」「扬声器」）
    case audioOutput(name: String)
    /// 播放控制。app 为 nil = 当前在播的那个 / 前台的播放器
    case media(MediaCommand, app: String?)
    /// 在 Apple Music 本地资料库里搜并播放
    case playSong(query: String)
    /// 新建备忘录
    case note(title: String?, body: String)
    /// 新建提醒事项。due 是 ISO 8601（本地时区），没有就不设时间
    case reminder(title: String, due: String?)
    /// 新建日历日程。start / end 是 ISO 8601（本地时区）
    case calendarEvent(title: String, start: String, end: String?)
    /// 把任务转交给 Claude 桌面版：打开新对话并预填 prompt，不发送
    case handoffToClaude(prompt: String)

    // —— 界面动作（需要先读界面，ref 来自 UISnapshot）——
    /// 触发菜单栏命令。path 是从顶层菜单到菜单项的标题，如 ["Controls", "Next"]
    case menu(path: [String])
    /// 按快捷键，如 "cmd+t"、"cmd+shift+n"
    case shortcut(keys: String)
    /// 点击 / 触发一个界面元素
    case press(ref: String)
    /// 往输入框里填文字（替换原有内容）
    case setValue(ref: String, text: String)

    // —— 截图动作（集成时加；只在「窗口读不到」并且附了该窗口截图的那一轮可用）——
    /// 在截图上的这个位置点一下。x / y 是截图的像素坐标（左上角为 0,0，请求里写明截图尺寸）；
    /// label 必填：模型认为自己点的是什么（按钮上的字或图标名）。安全规则拿它查「最后一步」，
    /// 但它是模型自己的描述，比 AX 读到的名字弱
    case clickAt(x: Int, y: Int, label: String)
    /// 往当前有焦点的输入框里打字（不替换、不回车）
    case typeText(String)

    // —— 不动手 ——
    /// 只回一句话（做不了、需要用户补充、或回答一个问题）
    case say(String)
}

enum WindowPlacement: String, Equatable, CaseIterable {
    case leftHalf, rightHalf, maximize, center, nextScreen
}

enum MediaCommand: String, Equatable, CaseIterable {
    case play, pause, toggle, next, previous
}

/// 一次规划的结果
struct DesktopPlan: Equatable {
    var actions: [DesktopAction]
    /// 多轮（集成时加）：false = 「先做这些，做完给我看新的屏幕」，执行方做完再读一次界面、再规划一轮；
    /// true = 这一轮做完就结束。模型没给这个字段时按 true（旧的一次性行为）
    var done: Bool = true
    /// 模型声明：这句话要在播放器里**开始放**音乐 / 音频（播放 X / play X）。App 据此在收尾时
    /// 核对播放器有没有真的出声（DesktopAgent.verifyPlayback）。没给 = false
    var expectsAudio: Bool = false
    /// 一次最多执行几步（超过整串拒绝）
    static let maxSteps = 8
}

/// 某一时刻前台 App 的界面，文字形式，给模型看、也给安全校验看
struct UISnapshot: Equatable {
    var bundleID: String
    var appName: String
    var windowTitle: String?
    /// 当前窗口里可操作的元素
    var elements: [UIElementInfo]
    /// 菜单栏命令（已展平）
    var menuItems: [MenuItemInfo]
    /// 读不到界面内容（自绘界面的 App、窗口不在眼前）时为 true，此时 elements 为空
    var windowUnreadable: Bool
    /// 网页内容（AXWebArea 之下）里找到的可操作元素个数（截断前）。等界面稳定时用：
    /// 浏览器刚 openURL 完，工具栏一直都在、页面内容还没长出来——只数总数会把「只有工具栏」判成稳定
    var webElementCount: Int = 0
}

struct UIElementInfo: Equatable {
    /// 本次快照内唯一的引用，如 "e12"。只在这一份快照里有效
    var ref: String
    /// AX 角色，如 "AXButton"、"AXTextField"
    var role: String
    /// 名字（标题 / 描述 / 占位文字里第一个非空的），可能为空
    var label: String
    /// 当前值（截断到 40 字），没有为 nil
    var value: String?
    /// 是不是密码框（AXSecureTextField）
    var isSecure: Bool
}

struct MenuItemInfo: Equatable {
    /// 从顶层菜单到这一项的标题
    var path: [String]
    var enabled: Bool
}

/// 一步或一整串执行完的结果。message 是给悬浮窗看的一句话（已本地化）
enum ActionOutcome: Equatable {
    /// 做完了
    case done(String)
    /// 停在了最后一步之前（发送 / 提交 / 付款 / 删除），等用户自己按
    case stoppedBeforeFinalStep(String)
    /// 本地规则不允许
    case refused(String)
    /// 想做但没做成
    case failed(String)
}

/// 安全校验的结论
enum SafetyVerdict: Equatable {
    case allow
    /// 这一步是「最后一步」：不执行，停在这里交给用户
    case stopBefore(reason: String)
    /// 整串拒绝
    case refuse(reason: String)
}
