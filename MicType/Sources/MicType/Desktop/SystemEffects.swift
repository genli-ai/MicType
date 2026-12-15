import Foundation
import CoreGraphics

// 系统动作的「动手」层。
// 为什么单独抽一个协议：每个动作拆成「算出要做什么」（纯函数，单测）和「真去做」（这里）。
// 单测换一个假实现，就能把整条 run() 跑通，又不会真的开 App、切音频、建备忘录。
// 所有方法都是同步的，只会在 SystemActions 的后台队列里调用，允许阻塞（各自带超时）。

/// 一个可打开的 App
struct SystemAppCandidate: Equatable {
    var bundleID: String?
    var url: URL
    /// 能认的名字：文件名、CFBundleName / DisplayName、中英文本地化名
    var names: [String]
    /// 正在运行（同 bundle 多份拷贝时优先它）
    var isRunning: Bool = false
}

struct SystemFileInfo: Equatable {
    var isDirectory: Bool
    /// 目录形式的包（.app / .pkg 之类），Finder 里看着像一个文件
    var isPackage: Bool
    var isExecutable: Bool
}

struct SystemSpotlightHit: Equatable {
    var path: String
    var date: Date
}

/// 屏幕几何，Cocoa 坐标（左下角原点，主屏在 (0,0)）
struct SystemScreenGeometry: Equatable {
    var frame: CGRect
    var visibleFrame: CGRect
}

/// 前台 App 的焦点窗口
enum SystemFocusedWindow {
    case noPermission
    /// 前台是 MicType 自己：不动自己的窗口
    case ownApp
    case noWindow
    case fullScreen
    /// frame 为 AX 坐标（左上角原点，主屏左上角为 (0,0)）；token 交回 setWindowFrame 用
    case window(frame: CGRect, token: AnyObject)
}

struct SystemAudioDevice: Equatable {
    var id: UInt32
    var name: String
    var isBuiltIn: Bool
}

enum SystemScriptResult: Equatable {
    case ok(String?)
    case error(code: Int)
    case timedOut
    /// 上一条脚本还卡着（等权限弹窗 / App 不响应），这次不排队
    case busy
}

enum SystemMenuPressResult: Equatable {
    case pressed
    case appNotRunning
    case noPermission
    case itemNotFound
}

enum SystemEventSaveResult: Equatable {
    case saved
    case denied
    case noDefaultList
    case failed
}

/// 要写进提醒事项的内容（已经过校验）
struct SystemReminderPlan: Equatable {
    var title: String
    /// nil = 不设时间
    var due: DateComponents?
    /// due 带具体时刻时同时设一个到点提醒
    var alarmDate: Date?
}

/// 要写进日历的日程（已经过校验）
struct SystemEventPlan: Equatable {
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
}

protocol SystemEffects: AnyObject {
    // 应用
    func appCatalog() -> [SystemAppCandidate]
    /// 打开 / 切到 App（会触发 reopen：最小化的窗口回来）
    func openApplication(at url: URL) -> Bool
    func runningBundleIDs() -> [String]
    func frontmostBundleID() -> String?

    // URL 与文件
    func openURL(_ url: URL) -> Bool
    func hasHandler(for url: URL) -> Bool
    func fileInfo(atPath path: String) -> SystemFileInfo?
    var homeDirectory: URL { get }
    /// nil = Spotlight 本身失败（超时 / 不可用）
    func spotlight(query: String, scope: URL) -> [SystemSpotlightHit]?

    // 窗口
    func screens() -> [SystemScreenGeometry]
    func focusedWindow() -> SystemFocusedWindow
    func setWindowFrame(_ frame: CGRect, token: AnyObject) -> Bool

    // 音频
    func outputDevices() -> [SystemAudioDevice]
    func defaultOutputDeviceID() -> UInt32?
    func setDefaultOutputDevice(_ id: UInt32) -> Bool
    /// 这个 App（含它的辅助进程）此刻有没有在往声音输出写数据（CoreAudio 进程对象的
    /// kAudioProcessPropertyIsRunningOutput）。nil = 读不到（接口失败）。
    /// 实测（网易云 3.x）：开始播放后约 0.1 s 变 true；**暂停后要好几秒才变回 false**——所以只拿它确认「在出声」
    func isOutputtingAudio(bundleID: String) -> Bool?
    /// 等一会儿（只在后台队列里用；单测里的假实现不真睡）
    func sleep(_ seconds: TimeInterval)

    // AppleScript 与菜单栏
    func runAppleScript(_ source: String, timeout: TimeInterval) -> SystemScriptResult
    /// 某个顶层菜单下的菜单项标题；nil = 读不到（没运行 / 没权限 / 没这个菜单）
    func menuItemTitles(bundleID: String, menuTitles: [String]) -> [String]?
    func pressMenuItem(bundleID: String, menuTitles: [String], itemTitle: String) -> SystemMenuPressResult

    // EventKit
    func saveReminder(_ plan: SystemReminderPlan) -> SystemEventSaveResult
    func saveEvent(_ plan: SystemEventPlan) -> SystemEventSaveResult

    var now: Date { get }
}
