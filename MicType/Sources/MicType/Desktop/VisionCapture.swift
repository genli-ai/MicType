import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

// 截图兜底（集成时加）：前台窗口的辅助功能树读不到（自绘界面：网易云音乐这类）时，
// 在**这一次操作命令的这一刻**只截**那一个窗口**交给规划模型看，模型用截图的像素坐标说点哪里（请求里写明截图尺寸）。
//
// 产品规矩（用户 2026-12-15 拍板）：
//   • 读得到的 App 永远不截图；
//   • 聊天 App 永远不截（微信同样读不到，但照样不碰），终端 / 密码管理器 / 系统授权窗口 / 隐私设置也不截；
//   • 只截目标 App 最前面那个窗口，不截全屏、不截别的 App；长边缩到 ≈1280，JPEG；
//   • 日志只记字节数、毫秒、尺寸。

/// 一张窗口截图（以及把模型坐标换回屏幕坐标要用的东西）
struct VisionImage: Equatable {
    let jpeg: Data
    let pixelWidth: Int
    let pixelHeight: Int
    /// 窗口在屏幕上的位置（全局坐标，主屏左上角为原点，单位 pt——与 CGEvent 鼠标坐标同一套）
    let windowFrame: CGRect
    let pid: pid_t
    let bundleID: String

    var dataURL: String { "data:image/jpeg;base64," + jpeg.base64EncodedString() }
    var pixels: VisionPixels { VisionPixels(width: pixelWidth, height: pixelHeight) }
    /// 缩略灰度图（VisionSignature.make），等界面稳定时比较前后两张用
    var signature: [UInt8] = []
}

/// 截图「变没变」：缩成 gridWidth 宽的灰度图逐格比。纯函数，单测钉住。
/// 格子要细（128 宽 ≈ 原图 10 px 一格）：转圈的加载图标只有 20 多 px，格子粗了平均灰度几乎不变
enum VisionSignature {
    static let gridWidth = 128
    /// 一格灰度差超过它才算这一格变了。2026-12-15 网易云实测（相隔 0.4 s 的两张截图）：
    /// 歌单加载的转圈图标在 128 宽的格子里，门槛 32 只剩 2 格变（看不出在动），门槛 12 有 16 格；同一画面 0 格
    static let cellThreshold = 12
    /// 变了的格子不超过这么多，仍算同一画面（容许光标闪烁这类一两格的变化）
    static let changedCellsAllowed = 3

    static func make(_ image: CGImage) -> [UInt8] {
        guard image.width > 0, image.height > 0 else { return [] }
        let w = gridWidth
        let h = max(1, Int((Double(image.height) * Double(w) / Double(image.width)).rounded()))
        var bytes = [UInt8](repeating: 0, count: w * h)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? bytes : []
    }

    /// 变了的格子数；尺寸不同（换了窗口）返回 nil
    static func changedCells(_ a: [UInt8], _ b: [UInt8]) -> Int? {
        guard a.count == b.count, !a.isEmpty else { return nil }
        var n = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > cellThreshold { n += 1 }
        return n
    }

    static func same(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard let n = changedCells(a, b) else { return false }
        return n <= changedCellsAllowed
    }
}

/// 截图的像素尺寸（发给模型的那张图）
struct VisionPixels: Equatable {
    let width: Int
    let height: Int
}

/// 什么时候截图：纯函数，单测钉住
enum VisionPolicy {
    static func shouldScreenshot(_ snapshot: UISnapshot) -> Bool {
        guard snapshot.windowUnreadable else { return false }
        let bundle = snapshot.bundleID.lowercased()
        if SafetyLexicon.chatBundles.contains(bundle) { return false }
        // 浏览器从不截图：网页内容是用户的私事，截图只给自绘界面的 App 兜底（2026-12-15 定）
        if SafetyLexicon.browserBundles.contains(bundle) { return false }
        if SafetyPolicy.boundaryRefusal(snapshot) != nil { return false }
        // 系统设置整个不截（隐私面板的名字可能还没进窗口标题）
        if SafetyLexicon.systemSettingsBundles.contains(bundle) { return false }
        return true
    }
}

/// 模型坐标 → 屏幕坐标：纯函数，单测钉住
enum VisionGeometry {
    /// 截图长边上限（像素）
    static let maxLongSide: CGFloat = 1280

    /// 截图像素坐标 → 屏幕点。坐标不在截图里返回 nil（模型胡写的、或按别的尺度写的坐标不点）。
    /// 以前是 0–1000 归一化：2026-12-15 网易云真机，OpenAI 一直给 1280×912 截图的像素，
    /// 被当成千分比后「我喜欢的音乐」落到上面一行的「我的」——所以改成像素，并在请求里写明尺寸
    static func screenPoint(x: Int, y: Int, pixels: VisionPixels, in frame: CGRect) -> CGPoint? {
        guard pixels.width > 0, pixels.height > 0, (0..<pixels.width).contains(x), (0..<pixels.height).contains(y),
              frame.width > 0, frame.height > 0 else { return nil }
        let px = frame.minX + CGFloat(x) / CGFloat(pixels.width) * frame.width
        let py = frame.minY + CGFloat(y) / CGFloat(pixels.height) * frame.height
        // 落在边上的点往里收 1 pt：正好点在窗口边框上，等于点到了别的窗口
        return CGPoint(x: min(max(px, frame.minX + 1), frame.maxX - 1),
                       y: min(max(py, frame.minY + 1), frame.maxY - 1))
    }

    /// 截图的像素尺寸：按窗口的像素尺寸，长边不超过 maxLongSide，不放大
    static func pixelSize(frame: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        let w = frame.width * scale, h = frame.height * scale
        let longSide = max(w, h)
        let factor = longSide > maxLongSide ? maxLongSide / longSide : 1
        return (max(1, Int((w * factor).rounded())), max(1, Int((h * factor).rounded())))
    }
}

enum VisionCaptureFailure: String, Error, Equatable {
    case noPermission
    case noWindow
    case failed
}

/// 屏幕录制权限：没有就**只请求一次**（系统弹窗），之后只当面说一句
enum ScreenCapturePermission {
    private static let requestedKey = "desktopVisionScreenCaptureRequested"

    static var granted: Bool { CGPreflightScreenCaptureAccess() }

    static func requestOnceIfNeeded(defaults: UserDefaults = .standard) {
        guard !granted, !defaults.bool(forKey: requestedKey) else { return }
        defaults.set(true, forKey: requestedKey)
        Log.info("Vision: requesting screen recording permission (once)")
        _ = CGRequestScreenCaptureAccess()
    }
}

enum VisionCapture {

    /// 截目标 App 最前面的那个普通窗口。completion 在主线程
    static func capture(pid: pid_t, bundleID: String,
                        completion: @escaping (Result<VisionImage, VisionCaptureFailure>) -> Void) {
        guard ScreenCapturePermission.granted else {
            ScreenCapturePermission.requestOnceIfNeeded()
            DispatchQueue.main.async { completion(.failure(.noPermission)) }
            return
        }
        let t0 = DispatchTime.now()
        Task {
            let result = await captureAsync(pid: pid, bundleID: bundleID)
            switch result {
            case .success(let image):
                Log.info("Vision capture bytes=\(image.jpeg.count) px=\(image.pixelWidth)x\(image.pixelHeight)"
                         + " window=\(Int(image.windowFrame.width))x\(Int(image.windowFrame.height))"
                         + " ms=\(Log.ms(since: t0))")
            case .failure(let failure):
                Log.info("Vision capture failed reason=\(failure.rawValue) ms=\(Log.ms(since: t0))")
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// 前后顺序以 CGWindowList 为准（它按从前到后排）；窗口位置也用它的 bounds（全局左上角坐标，与 CGEvent 一致）
    private static func frontWindow(of pid: pid_t) -> (CGWindowID, CGRect)? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var candidates: [(CGWindowID, CGRect)] = []
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let number = info[kCGWindowNumber as String] as? CGWindowID,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { continue }
            candidates.append((number, bounds))
        }
        return pickWindow(candidates)
    }

    /// 从前到后挑第一扇「像窗口」的：至少 80×80，且不是细长条。
    /// 2026-12-15 真机：Chrome 在主窗口前面还挂着几扇整屏宽、41 / 81 / 158 点高的层 0 窗口，
    /// 原先挑中 1920×81 那条，截图只有一条工具栏。全是长条时退回第一扇够大的
    static func pickWindow(_ candidates: [(CGWindowID, CGRect)]) -> (CGWindowID, CGRect)? {
        let bigEnough = candidates.filter { $0.1.width > 80 && $0.1.height > 80 }
        let windowLike = bigEnough.first { max($0.1.width, $0.1.height) / min($0.1.width, $0.1.height) <= maxAspect }
        return windowLike ?? bigEnough.first
    }

    /// 宽高比超过它就当作工具条 / 浮条，不当作要截的窗口
    static let maxAspect: CGFloat = 6

    private static func captureAsync(pid: pid_t, bundleID: String) async -> Result<VisionImage, VisionCaptureFailure> {
        guard let (windowID, frame) = frontWindow(of: pid) else { return .failure(.noWindow) }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                return .failure(.noWindow)
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let size = VisionGeometry.pixelSize(frame: frame.size, scale: CGFloat(filter.pointPixelScale))
            let config = SCStreamConfiguration()
            config.width = size.width
            config.height = size.height
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let jpeg = encodeJPEG(image) else { return .failure(.failed) }
            return .success(VisionImage(jpeg: jpeg, pixelWidth: image.width, pixelHeight: image.height,
                                        windowFrame: frame, pid: pid, bundleID: bundleID,
                                        signature: VisionSignature.make(image)))
        } catch {
            // 权限在两次检查之间被收回也走这里
            Log.warn("Vision capture error code=\((error as NSError).code)")
            return .failure(.failed)
        }
    }

    static func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.8) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

// MARK: - 执行截图动作

enum VisionCopy {
    static var clicked: String { tr("已点击", "Clicked") }
    static var typed: String { tr("已输入", "Typed") }
    static var badPoint: String { tr("位置不对，没有点", "That position is off, so nothing was clicked") }
    static var typeFailed: String { tr("没能输入文字", "Couldn't type the text") }
    static var noPermission: String {
        tr("这个窗口读不到。要让我看截图，请在系统设置的「隐私与安全性 → 屏幕录制」里允许 MicType",
           "I can't read this window. To let me see a screenshot, allow MicType under Privacy & Security → Screen Recording in System Settings.")
    }
}

/// 在截图那一轮执行 clickAt / typeText。动手前核对前台还是截图的那个 App；
/// 点击与粘贴都走 UIActionEnvironment（CGEvent 带着本进程号，HotkeyManager 的「用户输入」判定会滤掉它们）
final class VisionExecutor {
    static let shared = VisionExecutor(environment: LiveUIActionEnvironment())

    let env: UIActionEnvironment

    init(environment: UIActionEnvironment) {
        self.env = environment
    }

    /// 悬停之后等多久再按（够悬停样式出来；网页 / Electron 的 :hover 一帧就到，留些余量）
    static let hoverDelay: Double = 0.25

    static func handles(_ action: DesktopAction) -> Bool {
        switch action {
        case .clickAt, .typeText: return true
        default: return false
        }
    }

    /// 在 UIAccess 串行队列上执行，completion 在主线程
    func execute(_ action: DesktopAction, image: VisionImage, completion: @escaping (ActionOutcome) -> Void) {
        UISnapshotReader.queue.async {
            self.perform(action, image: image) { outcome in
                DispatchQueue.main.async { completion(outcome) }
            }
        }
    }

    /// 在调用线程上执行（单测直接调）
    func perform(_ action: DesktopAction, image: VisionImage, completion: @escaping (ActionOutcome) -> Void) {
        let kind = SystemActions.kind(action)
        let finish: (ActionOutcome, String) -> Void = { outcome, extra in
            Log.info("Vision action kind=\(kind) result=\(SystemActions.kind(outcome))" + (extra.isEmpty ? "" : " \(extra)"))
            completion(outcome)
        }
        // 前台换了 App：坐标属于那张截图，点下去会落到别人身上
        guard env.frontmostPID() == image.pid else {
            return finish(.failed(UIAccessCopy.screenChanged), "stale=appChanged")
        }
        switch action {
        case .clickAt(let x, let y, _):
            guard let point = VisionGeometry.screenPoint(x: x, y: y, pixels: image.pixels, in: image.windowFrame) else {
                return finish(.failed(VisionCopy.badPoint), "reason=out-of-range")
            }
            // 先把鼠标移过去、停一下再按：自绘界面的播放按钮常常悬停才出现。2026-12-15 网易云真机：
            // 直接点封面只出现悬停的 ▶、不播放；先悬停（像人手那样）再点同一点就开始播放
            env.hover(at: point)
            env.after(Self.hoverDelay) { [env] in
                guard env.frontmostPID() == image.pid else {
                    return finish(.failed(UIAccessCopy.screenChanged), "stale=appChanged")
                }
                env.click(at: point)
                finish(.done(VisionCopy.clicked), "hover=\(Self.hoverDelay)")
            }
        case .typeText(let text):
            env.paste(text, bundleID: image.bundleID) {
                finish(.done(VisionCopy.typed), "chars=\(text.count)")
            }
        default:
            finish(.failed(UIAccessCopy.notUIAction), "reason=not-mine")
        }
    }
}
