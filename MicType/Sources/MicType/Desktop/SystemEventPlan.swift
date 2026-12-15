import Foundation

/// 提醒事项 / 日程的日期解析与校验。纯函数。
/// 原则：日期只认严格的 ISO 8601，认不出就失败——绝不猜一个日期替用户写进日历。
enum SystemDateParsing {

    struct Parsed: Equatable {
        var date: Date
        /// false = 只有日期（全天）
        var hasTime: Bool
        var components: DateComponents
    }

    /// 接受：2026-12-16 / 2026-12-16T09:30 / 2026-12-16T09:30:00，可选带 Z 或 ±hh:mm。
    /// 不带时区按本地时区（契约如此）。拒绝：空串、自然语言、不存在的日期（2 月 30 日）、越界时刻。
    static func parse(_ raw: String, timeZone: TimeZone = .current) -> Parsed? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        // 用正则把形状卡死，再逐段校验数值——DateFormatter 的宽松回滚（2 月 30 日 → 3 月 2 日）一概不用
        let pattern = #"^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2}))?(Z|[+-]\d{2}:?\d{2})?)?$"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        func group(_ i: Int) -> String? {
            guard let r = Range(m.range(at: i), in: s) else { return nil }
            return String(s[r])
        }
        guard let y = group(1).flatMap(Int.init), let mo = group(2).flatMap(Int.init),
              let d = group(3).flatMap(Int.init) else { return nil }
        let hasTime = group(4) != nil
        let hh = group(4).flatMap(Int.init) ?? 0
        let mm = group(5).flatMap(Int.init) ?? 0
        let ss = group(6).flatMap(Int.init) ?? 0
        guard (1...12).contains(mo), (1...31).contains(d), (0...23).contains(hh),
              (0...59).contains(mm), (0...59).contains(ss), y >= 1970 else { return nil }

        var zone = timeZone
        if let tz = group(7) {
            if tz == "Z" {
                zone = TimeZone(secondsFromGMT: 0)!
            } else {
                let sign = tz.hasPrefix("-") ? -1 : 1
                let digits = tz.dropFirst().replacingOccurrences(of: ":", with: "")
                guard digits.count == 4, let h = Int(digits.prefix(2)), let mi = Int(digits.suffix(2)),
                      h <= 14, mi < 60, let z = TimeZone(secondsFromGMT: sign * (h * 3600 + mi * 60)) else { return nil }
                zone = z
            }
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        var comps = DateComponents()
        comps.year = y; comps.month = mo; comps.day = d
        if hasTime { comps.hour = hh; comps.minute = mm; comps.second = ss }
        var full = comps
        if !hasTime { full.hour = 0; full.minute = 0; full.second = 0 }
        guard let date = cal.date(from: full) else { return nil }
        // 回读一遍：日期不存在时 Calendar 会悄悄进位，对不上就拒绝
        let back = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard back.year == y, back.month == mo, back.day == d,
              back.hour == full.hour, back.minute == full.minute, back.second == full.second else { return nil }
        // 带了显式时区时，DateComponents 也要换回本地时区再交给 EventKit
        if group(7) != nil {
            var local = Calendar(identifier: .gregorian)
            local.timeZone = timeZone
            comps = local.dateComponents(hasTime ? [.year, .month, .day, .hour, .minute, .second] : [.year, .month, .day],
                                         from: date)
        }
        return Parsed(date: date, hasTime: hasTime, components: comps)
    }
}

enum SystemEventPlanning {

    enum Failure: Error, Equatable {
        case emptyTitle
        case badDate
        case endBeforeStart
    }

    static let maxTitleLength = 200

    static func reminder(title: String, due: String?, timeZone: TimeZone = .current) -> Result<SystemReminderPlan, Failure> {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .failure(.emptyTitle) }
        guard let due, !due.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .success(SystemReminderPlan(title: String(t.prefix(maxTitleLength)), due: nil, alarmDate: nil))
        }
        guard let p = SystemDateParsing.parse(due, timeZone: timeZone) else { return .failure(.badDate) }
        // 带具体时刻：加一个到点提醒，否则提醒事项里只有日期、到点不会响
        return .success(SystemReminderPlan(title: String(t.prefix(maxTitleLength)),
                                           due: p.components,
                                           alarmDate: p.hasTime ? p.date : nil))
    }

    /// 没有 end：有时刻的 = 1 小时；只有日期的 = 当天全天
    static func event(title: String, start: String, end: String?, timeZone: TimeZone = .current) -> Result<SystemEventPlan, Failure> {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .failure(.emptyTitle) }
        guard let s = SystemDateParsing.parse(start, timeZone: timeZone) else { return .failure(.badDate) }
        let allDay = !s.hasTime
        var endDate: Date
        if let end, !end.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let e = SystemDateParsing.parse(end, timeZone: timeZone) else { return .failure(.badDate) }
            // 一头有时刻一头没有：说不清是全天还是定时，宁可失败
            guard e.hasTime == s.hasTime else { return .failure(.badDate) }
            endDate = e.date
            if allDay { endDate = endDate.addingTimeInterval(24 * 3600 - 1) }
            guard endDate > s.date else { return .failure(.endBeforeStart) }
        } else {
            endDate = allDay ? s.date.addingTimeInterval(24 * 3600 - 1) : s.date.addingTimeInterval(3600)
        }
        return .success(SystemEventPlan(title: String(t.prefix(maxTitleLength)), start: s.date, end: endDate, isAllDay: allDay))
    }
}
