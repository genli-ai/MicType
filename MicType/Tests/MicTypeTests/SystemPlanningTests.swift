import XCTest
import CoreGraphics
@testable import MicType

/// 路径分类、脚本转义、窗口几何、日期解析、Claude 链接
final class SystemPlanningTests: XCTestCase {

    private let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)

    // MARK: - 路径

    func testExplicitPaths() {
        XCTAssertEqual(SystemPathQuery.classify("/Users/tester/a.pdf", home: home), .path("/Users/tester/a.pdf"))
        XCTAssertEqual(SystemPathQuery.classify("~/Downloads/x.pdf", home: home), .path("/Users/tester/Downloads/x.pdf"))
        XCTAssertEqual(SystemPathQuery.classify("~", home: home), .path("/Users/tester"))
        XCTAssertEqual(SystemPathQuery.classify("/tmp/../etc", home: home), .path("/etc"))
    }

    func testKnownFoldersZhEn() {
        let cases: [(String, SystemPathQuery.KnownFolder)] = [
            ("下载", .downloads), ("下载文件夹", .downloads), ("打开我的下载文件夹", .downloads), ("Downloads", .downloads),
            ("my downloads folder", .downloads), ("桌面", .desktop), ("Desktop", .desktop),
            ("文稿", .documents), ("文档", .documents), ("Documents", .documents),
            ("应用程序", .applications), ("Applications", .applications), ("图片", .pictures), ("Pictures", .pictures),
            ("影片", .movies), ("Movies", .movies), ("音乐", .music), ("Music", .music),
            ("个人", .home), ("Home", .home), ("主目录", .home),
        ]
        for (q, f) in cases { XCTAssertEqual(SystemPathQuery.classify(q, home: home), .folder(f), q) }
        XCTAssertEqual(SystemPathQuery.KnownFolder.applications.url(home: home).path, "/Applications")
        XCTAssertEqual(SystemPathQuery.KnownFolder.movies.url(home: home).path, "/Users/tester/Movies")
    }

    func testDescriptiveQueries() {
        guard case .search(let s) = SystemPathQuery.classify("the PDF I downloaded yesterday", home: home) else { return XCTFail() }
        XCTAssertEqual(s.kinds, [.pdf]); XCTAssertEqual(s.scope, .downloads); XCTAssertEqual(s.time, .yesterday)
        XCTAssertEqual(s.nameTerms, [])

        guard case .search(let z) = SystemPathQuery.classify("昨天下载的PDF", home: home) else { return XCTFail() }
        XCTAssertEqual(z.kinds, [.pdf]); XCTAssertEqual(z.scope, .downloads); XCTAssertEqual(z.time, .yesterday)

        guard case .search(let shot) = SystemPathQuery.classify("最新的截图", home: home) else { return XCTFail() }
        XCTAssertEqual(shot.kinds, [.screenshot]); XCTAssertTrue(shot.wantsLatest)

        guard case .search(let named) = SystemPathQuery.classify("the budget spreadsheet", home: home) else { return XCTFail() }
        XCTAssertEqual(named.kinds, [.excel]); XCTAssertEqual(named.nameTerms, ["budget"])

        // 「documents」里有「doc」，但不该被当成 Word
        guard case .search(let docs) = SystemPathQuery.classify("pdf in documents", home: home) else { return XCTFail() }
        XCTAssertEqual(docs.kinds, [.pdf]); XCTAssertEqual(docs.scope, .documents)
    }

    func testVagueQueries() {
        XCTAssertEqual(SystemPathQuery.classify("那个文件", home: home), .tooVague)
        XCTAssertEqual(SystemPathQuery.classify("the latest file", home: home), .tooVague)
        XCTAssertEqual(SystemPathQuery.classify("下载的", home: home), .tooVague)
        XCTAssertEqual(SystemPathQuery.classify("", home: home), .tooVague)
    }

    func testSpotlightQueryString() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Dubai")!
        let now = ISO8601DateFormatter().date(from: "2026-12-15T10:00:00Z")!
        var spec = SystemPathQuery.SearchSpec()
        spec.kinds = [.pdf]; spec.scope = .downloads; spec.time = .yesterday
        let q = SystemPathQuery.spotlightQuery(spec, now: now, calendar: cal)
        XCTAssertEqual(q, #"(kMDItemContentTypeTree == "com.adobe.pdf") && kMDItemDateAdded >= $time.iso(2026-12-13T20:00:00Z) && kMDItemDateAdded < $time.iso(2026-12-14T20:00:00Z)"#)

        spec = SystemPathQuery.SearchSpec(); spec.nameTerms = ["budget"]; spec.time = .today
        XCTAssertEqual(SystemPathQuery.spotlightQuery(spec, now: now, calendar: cal),
                       #"kMDItemFSName == "*budget*"cd && kMDItemFSContentChangeDate >= $time.iso(2026-12-14T20:00:00Z)"#)
    }

    func testSpotlightEscapeStripsQuotesAndWildcards() {
        XCTAssertEqual(SystemPathQuery.spotlightEscape(#"a"b\c*d?e"#), "abcde")
        XCTAssertEqual(SystemPathQuery.spotlightEscape("q3-report_v2"), "q3-report_v2")
    }

    func testRefusalList() {
        let plain = SystemFileInfo(isDirectory: false, isPackage: false, isExecutable: false)
        for p in ["/x/run.command", "/x/a.sh", "/x/a.SCPT", "/x/a.workflow", "/x/a.pkg", "/x/a.dmg", "/x/a.applescript",
                  "/x/a.zsh", "/x/a.terminal", "/x/a.mobileconfig", "/x/a.webloc", "/x/a.py"] {
            XCTAssertEqual(SystemPathQuery.refusal(path: p, info: plain), .runnable, p)
        }
        XCTAssertEqual(SystemPathQuery.refusal(path: "/Applications/Safari.app", info: nil), .isApp)
        XCTAssertEqual(SystemPathQuery.refusal(path: "/x/tool", info: SystemFileInfo(isDirectory: false, isPackage: false, isExecutable: true)), .runnable)
        XCTAssertEqual(SystemPathQuery.refusal(path: "/x/thing.bundlex", info: SystemFileInfo(isDirectory: true, isPackage: true, isExecutable: true)), .runnable)
        XCTAssertNil(SystemPathQuery.refusal(path: "/x/report.pdf", info: plain))
        XCTAssertNil(SystemPathQuery.refusal(path: "/x/Folder", info: SystemFileInfo(isDirectory: true, isPackage: false, isExecutable: true)),
                     "文件夹带执行位（可进入）是正常的")
    }

    // MARK: - AppleScript / HTML 转义

    func testAppleScriptLiteral() {
        XCTAssertEqual(SystemScriptText.literal("plain"), #""plain""#)
        XCTAssertEqual(SystemScriptText.literal(#"say "hi""#), #""say \"hi\"""#)
        XCTAssertEqual(SystemScriptText.literal(#"C:\path"#), #""C:\\path""#)
        XCTAssertEqual(SystemScriptText.literal("a\nb"), #""a" & linefeed & "b""#)
        XCTAssertEqual(SystemScriptText.literal("a\r\nb"), #""a" & linefeed & "b""#)
        XCTAssertEqual(SystemScriptText.literal("a\tb"), #""a\tb""#)
        XCTAssertEqual(SystemScriptText.literal("a\u{0}b\u{7}c\u{2028}d"), #""abcd""#)
        XCTAssertEqual(SystemScriptText.literal("中文"), #""中文""#)
        // 想跳出引号的注入：引号被转义，后面的话仍在字面量里
        let evil = SystemScriptText.literal(#"" & (do shell script "id") & ""#)
        XCTAssertEqual(evil, #""\" & (do shell script \"id\") & \"""#)
        XCTAssertEqual(SystemScriptText.literal(#"\""#), #""\\\"""#, "反斜杠 + 引号：两个都转义")
    }

    func testNotesHTML() {
        XCTAssertEqual(SystemScriptText.notesHTML("<script>alert(1)</script>"), "&lt;script&gt;alert(1)&lt;/script&gt;")
        XCTAssertEqual(SystemScriptText.notesHTML("A & B\nC"), "A &amp; B<br>C")
        XCTAssertEqual(SystemScriptText.notesHTML("&lt;"), "&amp;lt;", "已转义的也要再转一次，原样显示")
        XCTAssertEqual(SystemScriptText.notesHTML("x\r\ny"), "x<br>y")
    }

    func testNoteScript() {
        let s = SystemScriptText.newNote(title: #"Trip "A""#, body: "bring passport\n<b>tomorrow</b>")
        XCTAssertTrue(s.contains(#"name:"Trip \"A\"""#))
        XCTAssertTrue(s.contains(#"body:"bring passport<br>&lt;b&gt;tomorrow&lt;/b&gt;""#))
        XCTAssertTrue(s.contains(#"tell application id "com.apple.Notes""#))
        XCTAssertFalse(SystemScriptText.newNote(title: nil, body: "x").contains("name:"))
        XCTAssertFalse(SystemScriptText.newNote(title: "  ", body: "x").contains("name:"))
        // 只新建，脚本里没有 delete / send
        XCTAssertFalse(s.lowercased().contains("delete"))
        XCTAssertFalse(s.lowercased().contains("send"))
    }

    func testScriptErrorMapping() {
        XCTAssertEqual(SystemScriptText.failure(forCode: -1743), .notAuthorized)
        XCTAssertEqual(SystemScriptText.failure(forCode: -600), .appNotRunning)
        XCTAssertEqual(SystemScriptText.failure(forCode: -1712), .timedOut)
        XCTAssertEqual(SystemScriptText.failure(forCode: -2741), .other(-2741))
    }

    // MARK: - 窗口几何

    /// 主屏 1440×900（菜单栏 25），副屏 1920×1080 在右侧、底边比主屏低 200
    private let primary = SystemScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                               visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))
    private let secondary = SystemScreenGeometry(frame: CGRect(x: 1440, y: -200, width: 1920, height: 1080),
                                                 visibleFrame: CGRect(x: 1440, y: -200, width: 1920, height: 1055))

    private func place(_ p: WindowPlacement, _ ax: CGRect, _ screens: [SystemScreenGeometry]? = nil) -> CGRect? {
        try? SystemWindowLayout.target(p, windowAX: ax, screens: screens ?? [primary, secondary]).get()
    }

    func testFlipIsSelfInverse() {
        let r = CGRect(x: 10, y: 20, width: 300, height: 400)
        XCTAssertEqual(SystemWindowLayout.flip(r, primaryHeight: 900), CGRect(x: 10, y: 480, width: 300, height: 400))
        XCTAssertEqual(SystemWindowLayout.flip(SystemWindowLayout.flip(r, primaryHeight: 900), primaryHeight: 900), r)
    }

    func testPlacementsOnPrimary() {
        let w = CGRect(x: 100, y: 100, width: 800, height: 600)
        XCTAssertEqual(place(.leftHalf, w), CGRect(x: 0, y: 25, width: 720, height: 875))
        XCTAssertEqual(place(.rightHalf, w), CGRect(x: 720, y: 25, width: 720, height: 875))
        XCTAssertEqual(place(.maximize, w), CGRect(x: 0, y: 25, width: 1440, height: 875))
        XCTAssertEqual(place(.center, w), CGRect(x: 320, y: 162, width: 800, height: 600))
    }

    func testCenterShrinksOversizedWindow() {
        XCTAssertEqual(place(.center, CGRect(x: 0, y: 0, width: 3000, height: 2000), [primary]),
                       CGRect(x: 0, y: 25, width: 1440, height: 875))
    }

    func testPlacementsOnSecondaryUseItsVisibleFrame() {
        // 副屏上的窗口：AX y = 900 − (0 + 600) = 300
        let w = CGRect(x: 1500, y: 300, width: 800, height: 600)
        XCTAssertEqual(place(.leftHalf, w), CGRect(x: 1440, y: 45, width: 960, height: 1055))
        XCTAssertEqual(place(.rightHalf, w), CGRect(x: 2400, y: 45, width: 960, height: 1055))
        XCTAssertEqual(place(.maximize, w), CGRect(x: 1440, y: 45, width: 1920, height: 1055))
    }

    func testNextScreenKeepsRelativeFrameAndWraps() {
        let w = CGRect(x: 100, y: 100, width: 800, height: 600)
        XCTAssertEqual(place(.nextScreen, w), CGRect(x: 1573, y: 136, width: 1067, height: 723))
        // 从副屏再下一块 = 回到主屏，且落在主屏可见区内
        guard let back = place(.nextScreen, CGRect(x: 1573, y: 136, width: 1067, height: 723)) else { return XCTFail() }
        let cocoa = SystemWindowLayout.flip(back, primaryHeight: 900)
        XCTAssertTrue(primary.visibleFrame.contains(cocoa), "\(cocoa)")
        XCTAssertEqual(back.width, 800, accuracy: 1)
        XCTAssertEqual(back.height, 600, accuracy: 1)
    }

    func testNextScreenSingleDisplayFails() {
        let r = SystemWindowLayout.target(.nextScreen, windowAX: CGRect(x: 0, y: 0, width: 100, height: 100), screens: [primary])
        XCTAssertEqual(r, .failure(.singleScreen))
        XCTAssertEqual(SystemWindowLayout.target(.leftHalf, windowAX: .zero, screens: []), .failure(.noScreens))
    }

    func testOffscreenWindowUsesNearestScreen() {
        // 窗口被拖到副屏右边外面：按最近的屏（副屏）算
        let w = CGRect(x: 5000, y: 300, width: 400, height: 300)
        XCTAssertEqual(place(.maximize, w), CGRect(x: 1440, y: 45, width: 1920, height: 1055))
    }

    // MARK: - 日期

    private let dubai = TimeZone(identifier: "Asia/Dubai")!

    func testParsesStrictISO() {
        let p = SystemDateParsing.parse("2026-12-16T09:30", timeZone: dubai)
        XCTAssertEqual(p?.hasTime, true)
        XCTAssertEqual(p?.date, ISO8601DateFormatter().date(from: "2026-12-16T05:30:00Z"))
        XCTAssertEqual(p?.components.hour, 9)
        XCTAssertEqual(SystemDateParsing.parse("2026-12-16T09:30:15", timeZone: dubai)?.components.second, 15)
        XCTAssertEqual(SystemDateParsing.parse("2026-12-16 09:30", timeZone: dubai)?.hasTime, true)
        let d = SystemDateParsing.parse("2026-12-16", timeZone: dubai)
        XCTAssertEqual(d?.hasTime, false)
        XCTAssertNil(d?.components.hour)
        XCTAssertEqual(SystemDateParsing.parse("2028-02-29", timeZone: dubai)?.components.day, 29, "闰年")
        // 带时区：换算回本地
        let z = SystemDateParsing.parse("2026-12-16T09:30:00Z", timeZone: dubai)
        XCTAssertEqual(z?.date, ISO8601DateFormatter().date(from: "2026-12-16T09:30:00Z"))
        XCTAssertEqual(z?.components.hour, 13)
        XCTAssertEqual(SystemDateParsing.parse("2026-12-16T09:30+08:00", timeZone: dubai)?.components.hour, 5)
    }

    func testRejectsAnythingElse() {
        for s in ["", "tomorrow", "tomorrow 9am", "明天早上九点", "2026-02-30", "2026-02-29", "2026-13-01", "2026-00-10",
                  "2026-12-16T24:00", "2026-12-16T09:60", "2026/12/16", "16-12-2026", "2026-12-16T9:30",
                  "2026-12-16T09:30+25:00", "2026-12-16T09:30:00.000Z", "2026-12-16Tnoon", "12/16/2026", "1969-12-31"] {
            XCTAssertNil(SystemDateParsing.parse(s, timeZone: dubai), s)
        }
    }

    func testReminderPlans() {
        let timed = try? SystemEventPlanning.reminder(title: "  Passport ", due: "2026-12-16T09:00", timeZone: dubai).get()
        XCTAssertEqual(timed?.title, "Passport")
        XCTAssertEqual(timed?.due?.hour, 9)
        XCTAssertNotNil(timed?.alarmDate, "有时刻就设到点提醒")
        let dayOnly = try? SystemEventPlanning.reminder(title: "Passport", due: "2026-12-16", timeZone: dubai).get()
        XCTAssertNil(dayOnly?.alarmDate)
        XCTAssertNil(dayOnly?.due?.hour)
        let none = try? SystemEventPlanning.reminder(title: "Passport", due: nil, timeZone: dubai).get()
        XCTAssertNil(none?.due)
        XCTAssertEqual(SystemEventPlanning.reminder(title: "x", due: "next week", timeZone: dubai), .failure(.badDate))
        XCTAssertEqual(SystemEventPlanning.reminder(title: " ", due: nil, timeZone: dubai), .failure(.emptyTitle))
    }

    func testEventPlans() {
        let e = try? SystemEventPlanning.event(title: "Lunch", start: "2026-12-16T12:00", end: nil, timeZone: dubai).get()
        XCTAssertEqual(e.map { $0.end.timeIntervalSince($0.start) }, 3600, "没给结束 = 1 小时")
        XCTAssertEqual(e?.isAllDay, false)
        let e2 = try? SystemEventPlanning.event(title: "Lunch", start: "2026-12-16T12:00", end: "2026-12-16T13:30", timeZone: dubai).get()
        XCTAssertEqual(e2.map { $0.end.timeIntervalSince($0.start) }, 5400)
        let allDay = try? SystemEventPlanning.event(title: "Trip", start: "2026-12-16", end: nil, timeZone: dubai).get()
        XCTAssertEqual(allDay?.isAllDay, true)
        XCTAssertEqual(SystemEventPlanning.event(title: "x", start: "2026-12-16T12:00", end: "2026-12-16T11:00", timeZone: dubai),
                       .failure(.endBeforeStart))
        XCTAssertEqual(SystemEventPlanning.event(title: "x", start: "2026-12-16T12:00", end: "2026-12-16", timeZone: dubai),
                       .failure(.badDate), "一头全天一头定时：说不清，不猜")
        XCTAssertEqual(SystemEventPlanning.event(title: "x", start: "noon", end: nil, timeZone: dubai), .failure(.badDate))
        XCTAssertEqual(SystemEventPlanning.event(title: "x", start: "2026-12-16T12:00", end: "later", timeZone: dubai), .failure(.badDate))
    }

    // MARK: - Claude 链接

    func testClaudeLinkEncoding() {
        let l = SystemClaudeLink.links(prompt: "总结 a&b=c #1?\n第二行 +100%")
        XCTAssertEqual(l?.app.scheme, "claude")
        XCTAssertEqual(l?.truncated, false)
        let s = l?.app.absoluteString ?? ""
        XCTAssertTrue(s.hasPrefix("claude://claude.ai/new?q="))
        let q = String(s.dropFirst("claude://claude.ai/new?q=".count))
        for bad in ["&", "=", "#", "?", " ", "\n", "+"] { XCTAssertFalse(q.contains(bad), bad) }
        XCTAssertEqual(q.removingPercentEncoding, "总结 a&b=c #1?\n第二行 +100%")
        XCTAssertEqual(l?.web.absoluteString, "https://claude.ai/new?q=" + q)
        XCTAssertEqual(URLComponents(url: l!.web, resolvingAgainstBaseURL: false)?.queryItems?.first?.value,
                       "总结 a&b=c #1?\n第二行 +100%")
    }

    func testClaudeLinkTruncation() {
        let long = String(repeating: "字", count: 5000)
        let l = SystemClaudeLink.links(prompt: long)
        XCTAssertEqual(l?.truncated, true)
        let q = URLComponents(url: l!.web, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
        XCTAssertEqual(q.count, SystemClaudeLink.maxPromptCharacters)
        XCTAssertTrue(q.hasSuffix("…"))
        // 表情不会被截成半个
        let emoji = String(repeating: "👍🏽", count: 5000)
        let e = URLComponents(url: SystemClaudeLink.links(prompt: emoji)!.web, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
        XCTAssertEqual(e?.dropLast().allSatisfy { $0 == "👍🏽" }, true)
        XCTAssertNil(SystemClaudeLink.links(prompt: "   \n"))
    }
}
