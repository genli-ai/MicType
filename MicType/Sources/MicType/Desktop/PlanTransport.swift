import Foundation

// 规划请求的那一趟网络往返。
//
// 为什么不直接走 LLMClient.complete：规划要三样它给不了的东西——
//   ① 结构化输出（OpenAI 的 text.format json_schema / DeepSeek 的 response_format json_object）；
//   ② 不挂联网搜索（purpose = .command 会挂 web_search 工具，规划用不上、还拖慢）、推理 effort 取最低；
//   ③ 回包里的 input / output token 数（LLMClient.send 不往外交）。
// 所以请求体仍由 LLMClient 自己的纯函数（responsesBody / chatBody）拼，再叠上这三处差别；
// 凭据、明文 http 闸门、400 点名去参重发、Fast 档记忆、报错话术全部复用 LLMClient / LLMCatalog
// 的同一批函数，不另写一套口径。连接走 URLSession.shared，与 LLMClient.prewarm() 热好的连接池是同一个。

/// 一次规划请求的取消句柄（Esc）。cancel() 之后不再回调
final class PlanRequestHandle {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var finished = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// 返回 false = 已取消，别 resume
    func adopt(_ newTask: URLSessionDataTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return false }
        task = newTask
        return true
    }

    /// 只放行第一次「结束」（正常回包与硬超时可能同时到）
    func finishOnce() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !finished, !cancelled else { return false }
        finished = true
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let inflight = task
        task = nil
        lock.unlock()
        inflight?.cancel()
    }

    /// 硬超时用：中断在飞的那一趟，但不算用户取消
    fileprivate func abortInflight() {
        lock.lock()
        let inflight = task
        task = nil
        lock.unlock()
        inflight?.cancel()
    }
}

/// 一次规划的用量与耗时（日志、诊断、live 评测用；不含任何用户内容）
struct PlanUsage: Equatable {
    var provider: LLMProvider
    var model: String
    /// 发出请求到拿到回包（含 400 去参重发），毫秒
    var latencyMs: Int = 0
    var inputTokens: Int?
    var outputTokens: Int?
    var cachedTokens: Int?
    var serviceTier: String?
    /// 最终那一趟有没有带结构化输出参数（被 400 摘掉过就是 false）
    var structuredOutput: Bool = false
}

enum PlanTransport {

    enum Shape: Equatable {
        case responses
        case chat
    }

    static let promptCacheKey = "mictype-desktop-plan-v1"

    static func shape(for provider: LLMProvider) -> Shape {
        LLMClient.usesResponsesAPI(baseURL: Settings.shared.baseURL(for: provider)) ? .responses : .chat
    }

    // MARK: - 请求体（纯函数）

    /// 截图的清晰度：两家都认 high；≤1280 的图在 high 下不会再被缩（OpenAI 官方 images-vision 指南：
    /// gpt-5.6 系 high 档按 2048×2048 适配；DeepSeek guides/vision：high 保留原图）
    static let imageDetail = "high"

    static func body(shape: Shape, provider: LLMProvider, model: String, system: String, user: String,
                     maxOutputTokens: Int, fastTier: Bool, image: VisionImage? = nil) -> [String: Any] {
        switch shape {
        case .responses:
            var body = LLMClient.responsesBody(model: model, system: system, user: user, purpose: .command,
                                               temperature: nil, maxOutputTokens: maxOutputTokens,
                                               fastTier: fastTier, searchStyle: .unsupported)
            // 规划是格式化的小活：不要推理（astra 不吃 none 才退到 low）
            // 2026-12-15 live 对照：effort low 并不比 none 准（13/23 vs 10/23，都是键序 bug 造成的），
            // 修掉键序之后 none 23/23——所以保持 none，省下推理那一截延迟
            body["reasoning"] = ["effort": LLMCatalog.supportsEffortNone(model) ? "none" : "low"]
            body["prompt_cache_key"] = promptCacheKey
            // strict json_schema，不用 json_object：2026-12-15 live 实测 json_object 23/23 全被 400 拒
            //（推测是它要求 input 里出现 "json" 字样，报错原文没能取到，未核实）
            body["text"] = [
                "format": ["type": "json_schema", "name": "desktop_plan", "strict": true,
                           "schema": PlannerPrompt.jsonSchema] as [String: Any],
                "verbosity": "low",
            ] as [String: Any]
            body.removeValue(forKey: "tools")
            body.removeValue(forKey: "tool_choice")
            if let image = image {
                // Responses API 的图片输入：input 变成一条带 input_text + input_image 的 user 消息
                body["input"] = [[
                    "role": "user",
                    "content": [
                        ["type": "input_text", "text": user],
                        ["type": "input_image", "image_url": image.dataURL, "detail": imageDetail],
                    ] as [[String: Any]],
                ] as [String: Any]]
            }
            return body
        case .chat:
            // purpose 传 nil：一个搜索参数都不挂。DeepSeek 的 thinking:disabled 由 chatBody 自己加；
            // 温度 0：同一句话每次规划出同一份步骤（DeepSeek 文档对结构化 / 代码任务也建议 0）
            var body = LLMClient.chatBody(model: model,
                                          messages: [["role": "system", "content": system],
                                                     ["role": "user", "content": user]],
                                          temperature: 0, purpose: nil, provider: provider,
                                          maxOutputTokens: maxOutputTokens, fastTier: fastTier)
            // JSON 模式（DeepSeek 官方 guides/json_mode：提示词里要出现 "json" 字样并给示例——系统提示词有）
            body["response_format"] = ["type": "json_object"]
            if let image = image {
                // OpenAI 兼容的 chat 图片输入（DeepSeek guides/vision：deepseek-flash 认 image_url 数据 URL）
                body["messages"] = [
                    ["role": "system", "content": system],
                    ["role": "user", "content": [
                        ["type": "text", "text": user],
                        ["type": "image_url", "image_url": ["url": image.dataURL, "detail": imageDetail]],
                    ] as [[String: Any]]],
                ] as [[String: Any]]
            }
            return body
        }
    }

    /// 回包里的 token 数：(输入, 输出, 缓存命中)
    static func tokenCounts(_ json: [String: Any], shape: Shape) -> (Int?, Int?, Int?) {
        guard let usage = json["usage"] as? [String: Any] else { return (nil, nil, nil) }
        switch shape {
        case .responses:
            let cached = (usage["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
            return (usage["input_tokens"] as? Int, usage["output_tokens"] as? Int, cached)
        case .chat:
            // DeepSeek 报 prompt_cache_hit_tokens；OpenAI 兼容端点报 prompt_tokens_details.cached_tokens
            let cached = (usage["prompt_cache_hit_tokens"] as? Int)
                ?? ((usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int)
            return (usage["prompt_tokens"] as? Int, usage["completion_tokens"] as? Int, cached)
        }
    }

    // MARK: - 发送

    /// completion 在主线程：(模型输出文本, 失败话术, 用量)。文本非 nil 即成功。
    static func send(system: String, user: String, provider: LLMProvider, model: String,
                     timeout: TimeInterval, maxOutputTokens: Int, apiKeyOverride: String? = nil,
                     image: VisionImage? = nil,
                     handle: PlanRequestHandle,
                     completion: @escaping (String?, String?, PlanUsage) -> Void) {
        let started = DispatchTime.now()
        let usage = PlanUsage(provider: provider, model: model)

        func finish(_ text: String?, _ failure: String?, _ final: PlanUsage,
                    action: OverlayErrorAction? = nil) {
            DispatchQueue.main.async {
                guard handle.finishOnce() else { return }
                var record = LLMUsage(cachedTokens: final.cachedTokens, serviceTier: final.serviceTier)
                record.failureAction = action
                LLMUsageSink.shared.record(record)
                completion(text, failure, final)
            }
        }

        guard !handle.isCancelled else { return }
        guard let apiKey = apiKeyOverride ?? LLMClient.credential(for: provider) else {
            finish(nil, UserMessage.keyMissing(for: provider), usage, action: .openSettings)
            return
        }
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finish(nil, UserMessage.noModelName, usage)
            return
        }
        var base = Settings.shared.baseURL(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        if base.hasSuffix("/") { base = String(base.dropLast()) }
        guard !base.isEmpty else {
            finish(nil, UserMessage.endpointIncomplete, usage)
            return
        }
        // 与 LLMClient.dispatch 同一道闸：明文 http 只许发往本机
        guard !LLMCatalog.isCleartextToRemoteHost(base) else {
            Log.warn("Desktop plan blocked: cleartext http to a non-loopback host")
            finish(nil, LLMCatalog.cleartextBlockedCopy, usage)
            return
        }
        let shape = LLMClient.usesResponsesAPI(baseURL: base) ? Shape.responses : Shape.chat
        let fastTier = LLMClient.asksForFastTier(provider: provider, baseURL: base, model: model,
                                                 refusedModels: FastTierMemory.shared.models)
        let body = self.body(shape: shape, provider: provider, model: model, system: system, user: user,
                             maxOutputTokens: maxOutputTokens, fastTier: fastTier, image: image)
        guard let url = URL(string: base + (shape == .responses ? "/responses" : "/chat/completions")) else {
            finish(nil, UserMessage.invalidEndpoint, usage)
            return
        }

        // 硬超时：URLRequest.timeoutInterval 是「空闲」超时，慢慢滴数据的连接能拖过它；
        // 语音交互要的是一个总时长上限
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            guard !handle.isCancelled else { return }
            handle.abortInflight()
            var timedOut = usage
            timedOut.latencyMs = Log.ms(since: started)
            finish(nil, LLMCatalog.timeoutCopy().text, timedOut)
        }

        func attempt(_ body: [String: Any], stripsLeft: Int) {
            guard !handle.isCancelled else { return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = timeout
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            // .sortedKeys：① strict json_schema 按 schema 的键序输出，键序必须固定（判别字段 action 排第一）；
            // ② 请求体逐字节稳定，prompt caching 才命中得了（不排序时 Swift 字典每次序列化顺序都可能不同）
            request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            var attemptUsage = usage
            attemptUsage.structuredOutput = body["response_format"] != nil
                || ((body["text"] as? [String: Any])?["format"] != nil)

            let task = URLSession.shared.dataTask(with: request) { data, response, error in
                guard !handle.isCancelled else { return }
                var final = attemptUsage
                final.latencyMs = Log.ms(since: started)
                var json: [String: Any]?
                if let data = data, let object = try? JSONSerialization.jsonObject(with: data) {
                    json = object as? [String: Any]
                }
                if let error = error {
                    let code = (error as NSError).code
                    if code == NSURLErrorCancelled { return }   // 硬超时或 Esc，已各自交代
                    if code == NSURLErrorTimedOut {
                        finish(nil, LLMCatalog.timeoutCopy().text, final)
                    } else {
                        Log.warn("Desktop plan network error code=\(code)")
                        finish(nil, UserMessage.networkError, final)
                    }
                    return
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status != 200 {
                    let err = json?["error"] as? [String: Any]
                    let message = err?["message"] as? String
                    let code = [err?["code"] as? String, err?["type"] as? String]
                        .compactMap { $0 }.joined(separator: " ")
                    // 与 LLMClient.send 同一条兜底：400 点名某参数 → 摘掉重发
                    if status == 400, stripsLeft > 0,
                       let param = LLMClient.unsupportedParameterName(in: message ?? ""),
                       let stripped = LLMClient.stripping(parameter: param, from: body) {
                        if LLMClient.refusesFastTier(parameter: param) {
                            FastTierMemory.shared.remember(model: model)
                        }
                        Log.warn("Desktop plan 400 rejected parameter \(param) - retrying without it")
                        attempt(stripped, stripsLeft: stripsLeft - 1)
                        return
                    }
                    let copy = LLMCatalog.describeHTTPError(status: status, provider: provider,
                                                            code: code.isEmpty ? nil : code, message: message)
                    Log.warn("Desktop plan HTTP \(status) provider=\(provider.rawValue) code=\(code) message="
                             + String((message ?? "").prefix(200)))
                    finish(nil, copy.text, final, action: copy.action)
                    return
                }
                guard let json = json else {
                    finish(nil, UserMessage.unreadableResponse, final)
                    return
                }
                let tokens = tokenCounts(json, shape: shape)
                final.inputTokens = tokens.0
                final.outputTokens = tokens.1
                final.cachedTokens = tokens.2
                switch shape {
                case .responses:
                    let payload = LLMClient.parseResponsesPayload(json)
                    final.serviceTier = payload.serviceTier
                    if payload.truncated {
                        finish(nil, UserMessage.outputTruncated, final)
                    } else if let text = payload.text {
                        finish(text, nil, final)
                    } else {
                        finish(nil, UserMessage.modelReturnedNothing, final)
                    }
                case .chat:
                    let payload = LLMClient.parseChatPayload(json)
                    final.serviceTier = payload.serviceTier
                    if payload.truncated {
                        finish(nil, UserMessage.outputTruncated, final)
                    } else if let text = payload.text {
                        finish(text, nil, final)
                    } else {
                        // DeepSeek JSON 模式偶尔回全空白（官方文档点名的已知情况）
                        finish(nil, payload.unparsable ? UserMessage.unreadableResponse
                                                       : UserMessage.modelReturnedNothing, final)
                    }
                }
            }
            guard handle.adopt(task) else { return }
            task.resume()
        }
        attempt(body, stripsLeft: 2)
    }
}
