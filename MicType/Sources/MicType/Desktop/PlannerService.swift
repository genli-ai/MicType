import Foundation

// 规划器入口：口述 + 前台界面快照 → DesktopPlan（或一个能当面说的错误）。
// 只规划、不执行，也不做安全判定——集成方拿到计划后必须再过 SafetyPolicy.evaluate。

/// 一次规划的结果
struct PlanReply {
    var result: Result<DesktopPlan, DesktopPlanner.PlannerError>
    var usage: PlanUsage
    /// 模型原始输出。**只给单测 / live 评测看**：里面可能有用户说的话和屏幕内容，不进日志
    var rawOutput: String?
}

enum DesktopPlanner {

    /// 一次规划的总时长上限。语音交互里 12 s 已经是用户愿意盯着悬浮窗等的极限
    /// （与润色的 baseTimeout 同量级）；不做网络重试，理由同 AgentService.commandNetworkRetries
    static let timeout: TimeInterval = 12
    /// 输出额度：最长的计划是「填好一封邮件」，几百 token；给足余量防截断
    static let maxOutputTokens = 1024

    /// 快照序列化器。界面读取那一块有自己的实现时，集成方在启动时把它换掉
    static var snapshotSerializer: (UISnapshot) -> String = PlanSnapshotText.serialize

    enum PlannerError: Error, Equatable {
        /// 网络 / 服务商的失败，话术已本地化（来自 LLMCatalog / UserMessage）
        case request(String)
        /// 模型回了东西，但不是一份合规的计划
        case parse(PlanParseError)
        /// 口述是空的
        case emptyUtterance

        /// 悬浮窗上那一句
        var message: String {
            switch self {
            case .request(let text): return text
            case .parse(let error): return error.message
            case .emptyUtterance: return tr("没听到要做什么", "I didn't catch what to do.")
            }
        }
    }

    /// 发给模型的两段文字（纯函数，单测钉住）
    static func messages(utterance: String, snapshot: UISnapshot?, now: Date,
                         timeZone: TimeZone = .current,
                         uiLanguage: AppLanguage = L10n.shared.language,
                         history: [PlanStep] = [],
                         image: VisionImage? = nil,
                         apps: PlanAppContext? = nil,
                         notes: [String] = []) -> (system: String, user: String) {
        let screen = snapshot.map { snapshotSerializer($0) }
        return (PlannerPrompt.system,
                PlannerPrompt.user(utterance: utterance, screenText: screen, now: now,
                                   timeZone: timeZone, uiLanguage: uiLanguage, history: history,
                                   screenshotAttached: image != nil, screenshotPixels: image?.pixels,
                                   apps: apps, notes: notes))
    }

    /// 规划一次。completion 在主线程；返回的句柄供 Esc 取消（取消后不回调）。
    /// - provider / apiKeyOverride：默认就是当前生效的那一家与钥匙串里的 Key；live 评测才显式传
    @discardableResult
    static func plan(utterance: String, snapshot: UISnapshot?, now: Date = Date(),
                     provider: LLMProvider = Settings.shared.llmProvider,
                     apiKeyOverride: String? = nil,
                     timeZone: TimeZone = .current,
                     uiLanguage: AppLanguage = L10n.shared.language,
                     history: [PlanStep] = [],
                     image: VisionImage? = nil,
                     apps: PlanAppContext? = nil,
                     notes: [String] = [],
                     timeout: TimeInterval = DesktopPlanner.timeout,
                     completion: @escaping (PlanReply) -> Void) -> PlanRequestHandle {
        let handle = PlanRequestHandle()
        let model = LLMCatalog.commandDefault(for: provider)
        guard !utterance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let usage = PlanUsage(provider: provider, model: model)
            DispatchQueue.main.async {
                completion(PlanReply(result: .failure(.emptyUtterance), usage: usage, rawOutput: nil))
            }
            return handle
        }
        let prompt = messages(utterance: utterance, snapshot: snapshot, now: now,
                              timeZone: timeZone, uiLanguage: uiLanguage, history: history, image: image,
                              apps: apps, notes: notes)
        PlanTransport.send(system: prompt.system, user: prompt.user, provider: provider, model: model,
                           timeout: timeout, maxOutputTokens: maxOutputTokens,
                           apiKeyOverride: apiKeyOverride, image: image, handle: handle) { text, failure, usage in
            let tokens = "in=\(usage.inputTokens.map(String.init) ?? "-")"
                + " out=\(usage.outputTokens.map(String.init) ?? "-")"
                + " cached=\(usage.cachedTokens.map(String.init) ?? "-")"
            guard let text = text else {
                Log.warn("Desktop plan failed provider=\(provider.rawValue) ms=\(usage.latencyMs) \(tokens)")
                completion(PlanReply(result: .failure(.request(failure ?? UserMessage.commandFailed)),
                                     usage: usage, rawOutput: nil))
                return
            }
            do {
                // 后面几轮（有历史）允许「没有新动作了」
                let plan = try PlanParser.parse(text, snapshot: snapshot, allowEmpty: !history.isEmpty,
                                                hasImage: image != nil, imagePixels: image?.pixels)
                // 只记数量与耗时：动作内容里有用户说的话
                Log.info("Desktop plan ok provider=\(provider.rawValue) ms=\(usage.latencyMs) \(tokens)"
                         + " actions=\(plan.actions.count) done=\(plan.done) round=\(history.isEmpty ? "first" : "later") image=\(image != nil)")
                completion(PlanReply(result: .success(plan), usage: usage, rawOutput: text))
            } catch let error as PlanParseError {
                Log.warn("Desktop plan unparsable provider=\(provider.rawValue) ms=\(usage.latencyMs)"
                         + " \(tokens) reason=\(error.logTag)")
                completion(PlanReply(result: .failure(.parse(error)), usage: usage, rawOutput: text))
            } catch {
                completion(PlanReply(result: .failure(.parse(.notJSON)), usage: usage, rawOutput: text))
            }
        }
        return handle
    }
}
