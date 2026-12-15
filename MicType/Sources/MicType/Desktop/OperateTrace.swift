import Foundation

/// 一次操作模式的「说了什么 → 每轮计划 → 每步结果 → 悬浮窗那句话」，用来事后排查「它做错了」。
///
/// **只写进听写历史**（Transcripts 下按天的纯文本，与听写同一个开关 `Settings.keepHistory`），
/// 永远不进 mictype-*.log：主日志只有种类和毫秒。
/// 不存截图、不存快照原文；setValue / typeText 只记字数，不记打进去的字；密码框的值任何时候都不出现
/// （快照里的 value 根本不读，元素只写 ref + 角色 + 名字）。
struct OperateTrace: Equatable {
    /// 识别出来的那句话
    var utterance: String
    /// 每轮一行计划 + 每步一行结果（已经是排好的文本，见 OperateTraceText）
    var lines: [String]
    /// 结果：种类 + 悬浮窗上那句话（Esc 取消 = "cancelled"）
    var result: String
}

enum OperateTraceText {
    static let limit = 80

    private static func q(_ text: String) -> String { PlanSnapshotText.quoted(text, limit: limit) }

    /// 一轮的计划：`round 2: press e3 AXButton "OK"; setValue e5 AXTextField "Search" chars=7 | done=true safety=allowAll`
    static func round(_ number: Int, plan: DesktopPlan, snapshot: UISnapshot?, safety: String) -> String {
        let actions = plan.actions.map { describe($0, snapshot: snapshot) }.joined(separator: "; ")
        return "round \(number): \(actions) | done=\(plan.done) safety=\(safety)"
    }

    /// 一步的结果：`  3. setValue -> done: 已填入`
    static func step(_ number: Int, action: DesktopAction, outcome: ActionOutcome) -> String {
        "  \(number). \(SystemActions.kind(action)) -> \(self.outcome(outcome))"
    }

    static func outcome(_ outcome: ActionOutcome, limit: Int = limit) -> String {
        switch outcome {
        case .done(let m): return "done: " + PlanSnapshotText.clean(m, limit: limit)
        case .stoppedBeforeFinalStep(let m): return "stopped: " + PlanSnapshotText.clean(m, limit: limit)
        case .refused(let m): return "refused: " + PlanSnapshotText.clean(m, limit: limit)
        case .failed(let m): return "failed: " + PlanSnapshotText.clean(m, limit: limit)
        }
    }

    /// 动作 + 参数。打进去的字（setValue / typeText）只记字数
    static func describe(_ action: DesktopAction, snapshot: UISnapshot?) -> String {
        switch action {
        case .openApp(let n): return "openApp " + q(n)
        case .openURL(let u): return "openURL " + q(u)
        case .openPath(let p): return "openPath " + q(p)
        case .openSettings(let p): return "openSettings " + q(p)
        case .window(let w): return "window " + w.rawValue
        case .audioOutput(let n): return "audioOutput " + q(n)
        case .media(let c, let app): return "media " + c.rawValue + (app.map { " " + q($0) } ?? "")
        case .playSong(let s): return "playSong " + q(s)
        case .note(let title, let body): return "note " + (title.map(q) ?? "-") + " chars=\(body.count)"
        case .reminder(let t, let due): return "reminder " + q(t) + (due.map { " due=" + q($0) } ?? "")
        case .calendarEvent(let t, let start, let end):
            return "calendarEvent " + q(t) + " start=" + q(start) + (end.map { " end=" + q($0) } ?? "")
        case .handoffToClaude(let prompt): return "handoffToClaude chars=\(prompt.count)"
        case .menu(let path): return "menu " + q(path.joined(separator: " > "))
        case .shortcut(let k): return "shortcut " + k
        case .press(let ref): return "press " + element(ref, in: snapshot)
        case .setValue(let ref, let text): return "setValue " + element(ref, in: snapshot) + " chars=\(text.count)"
        case .clickAt(let x, let y, let label): return "clickAt \(x),\(y) " + q(label)
        case .typeText(let text): return "typeText chars=\(text.count)"
        case .say(let s): return "say " + q(s)
        }
    }

    /// `e3 AXButton "OK"`：只取 ref、角色、名字，不取 value
    static func element(_ ref: String, in snapshot: UISnapshot?) -> String {
        guard let info = snapshot?.elements.first(where: { $0.ref == ref }) else {
            return PlanSnapshotText.clean(ref, limit: 16) + " (not on screen)"
        }
        return info.ref + " " + info.role + " " + q(info.label) + (info.isSecure ? " secure" : "")
    }
}
