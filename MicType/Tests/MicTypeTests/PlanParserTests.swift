import XCTest
@testable import MicType

/// 规划输出解析：接受表 + 拒绝表。拒绝表里每一行都是「宁可不做也不执行一份没读懂的计划」
final class PlanParserTests: XCTestCase {

    private let finder = PlanFixtures.finder
    private let mail = PlanFixtures.mailComposer

    private func parse(_ text: String, _ snapshot: UISnapshot? = PlanFixtures.finder) throws -> [DesktopAction] {
        try PlanParser.parse(text, snapshot: snapshot).actions
    }

    private func assertRejects(_ text: String, _ expected: PlanParseError,
                               snapshot: UISnapshot? = PlanFixtures.finder,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try PlanParser.parse(text, snapshot: snapshot), file: file, line: line) { error in
            XCTAssertEqual(error as? PlanParseError, expected, text, file: file, line: line)
        }
    }

    // MARK: - 接受

    func testAcceptsEverySystemAction() throws {
        let json = """
        {"actions":[
         {"action":"openApp","name":"WeChat"},
         {"action":"openURL","url":"https://github.com"},
         {"action":"openPath","query":"~/Downloads"},
         {"action":"openSettings","pane":"Bluetooth"},
         {"action":"window","placement":"leftHalf"},
         {"action":"audioOutput","name":"AirPods"},
         {"action":"media","command":"next","app":null},
         {"action":"playSong","query":"晴天"},
         {"action":"note","title":null,"body":"明天带护照"},
         {"action":"reminder","title":"Call the bank","due":"2026-12-16T16:00:00"},
         {"action":"calendarEvent","title":"Meeting","start":"2026-12-21T10:00:00","end":"2026-12-21T11:00:00"},
         {"action":"handoffToClaude","prompt":"Draft an email; save as draft, do not send."},
         {"action":"say","text":"OK"}
        ]}
        """
        XCTAssertEqual(try parse(json, nil), [
            .openApp(name: "WeChat"), .openURL("https://github.com"), .openPath(query: "~/Downloads"),
            .openSettings(pane: "Bluetooth"), .window(.leftHalf), .audioOutput(name: "AirPods"),
            .media(.next, app: nil), .playSong(query: "晴天"), .note(title: nil, body: "明天带护照"),
            .reminder(title: "Call the bank", due: "2026-12-16T16:00:00"),
            .calendarEvent(title: "Meeting", start: "2026-12-21T10:00:00", end: "2026-12-21T11:00:00"),
            .handoffToClaude(prompt: "Draft an email; save as draft, do not send."), .say("OK"),
        ])
    }

    func testAcceptsUIActionsAgainstTheSnapshot() throws {
        let json = """
        {"actions":[{"action":"setValue","ref":"e1","text":"zhangsan@example.com"},
         {"action":"setValue","ref":"e3","text":"Friday meeting"},
         {"action":"menu","path":["Format","Make Plain Text"]},
         {"action":"shortcut","keys":"Cmd + Shift + N"},
         {"action":"press","ref":"e6"}]}
        """
        XCTAssertEqual(try parse(json, mail), [
            .setValue(ref: "e1", text: "zhangsan@example.com"),
            .setValue(ref: "e3", text: "Friday meeting"),
            .menu(path: ["Format", "Make Plain Text"]),
            .shortcut(keys: "cmd+shift+n"),
            .press(ref: "e6"),
        ])
    }

    func testToleratesCodeFences() throws {
        let inner = #"{"actions":[{"action":"window","placement":"maximize"}]}"#
        for text in ["```json\n\(inner)\n```", "```\n\(inner)\n```", "  \n\(inner)\n  "] {
            XCTAssertEqual(try parse(text), [.window(.maximize)], text)
        }
    }

    func testBracesInsideStringsDoNotConfuseTheScanner() throws {
        let json = #"{"actions":[{"action":"note","title":"a } b","body":"{x} \"quoted\" ]"}]}"#
        XCTAssertEqual(try parse(json), [.note(title: "a } b", body: "{x} \"quoted\" ]")])
    }

    func testMenuPathEllipsisVariantsMapToTheSnapshotsSpelling() throws {
        let json = #"{"actions":[{"action":"menu","path":["Finder","Empty Trash..."]}]}"#
        XCTAssertEqual(try parse(json), [.menu(path: ["Finder", "Empty Trash…"])])
    }

    func testOptionalFieldsMayBeMissingNullOrEmpty() throws {
        XCTAssertEqual(try parse(#"{"actions":[{"action":"media","command":"pause"}]}"#), [.media(.pause, app: nil)])
        XCTAssertEqual(try parse(#"{"actions":[{"action":"reminder","title":"x","due":null}]}"#),
                       [.reminder(title: "x", due: nil)])
        XCTAssertEqual(try parse(#"{"actions":[{"action":"note","title":"","body":"b"}]}"#),
                       [.note(title: nil, body: "b")])
    }

    func testSetValueMayClearAField() throws {
        XCTAssertEqual(try parse(#"{"actions":[{"action":"setValue","ref":"e3","text":""}]}"#),
                       [.setValue(ref: "e3", text: "")])
    }

    func testShortcutNormalisation() {
        let table: [(String, String?)] = [
            ("cmd+t", "cmd+t"), ("Command+T", "cmd+t"), ("shift+cmd+n", "cmd+shift+n"),
            ("opt + cmd + left", "cmd+opt+left"), ("ctrl+alt+delete", "ctrl+opt+delete"),
            ("cmd+Enter", "cmd+return"), ("Return", "return"), ("cmd+backspace", "cmd+delete"),
            ("cmd+,", "cmd+,"), ("cmd++", "cmd+="), ("cmd+plus", "cmd+="), ("F5", "f5"), ("esc", "esc"),
            ("cmd+shift", nil), ("cmd+a+b", nil), ("cmd+cmd+a", nil), ("", nil), ("hyper+x", nil),
            ("cmd+", nil),
        ]
        for (raw, expected) in table {
            XCTAssertEqual(PlanParser.normalizeShortcut(raw), expected, raw)
        }
    }

    func testISODates() {
        let good = ["2026-12-16", "2026-12-16T16:00", "2026-12-16T16:00:00", "2026-12-16T16:00:00Z",
                    "2026-12-16T16:00:00+04:00", "2028-02-29T09:30:00", "2026-12-16T16:00:00.250"]
        let bad = ["tomorrow 4pm", "2026-12-16 16:00", "2026-02-30T10:00:00", "2026-13-01",
                   "2026-12-16T24:00:00", "16/12/2026", "2026-12-16T16", "2026-12-16T16:00:00 Dubai", ""]
        for text in good { XCTAssertTrue(PlanParser.isISODate(text), text) }
        for text in bad { XCTAssertFalse(PlanParser.isISODate(text), text) }
    }

    // MARK: - 拒绝

    func testRejectionTable() {
        assertRejects("", .emptyOutput)
        assertRejects("   \n ", .emptyOutput)
        assertRejects(#"Here is the plan: {"actions":[{"action":"say","text":"x"}]}"#, .notJSON)
        assertRejects(#"{"actions":[{"action":"say","text":"x"}]} Hope this helps!"#, .trailingContent)
        assertRejects(#"{"actions":[{"action":"say","text":"x"}]}{"actions":[]}"#, .trailingContent)
        assertRejects("```json\n{\"actions\":[{\"action\":\"say\",\"text\":\"x\"}]}", .trailingContent)
        assertRejects(#"{"actions":[{"action":"say","text":"x"}"#, .notJSON)
        assertRejects(#"[{"action":"say","text":"x"}]"#, .notJSON)
        assertRejects(#"{"steps":[{"action":"say","text":"x"}]}"#, .missingActions)
        assertRejects(#"{"actions":"say hi"}"#, .missingActions)
        assertRejects(#"{"actions":[]}"#, .noActions)
        assertRejects(#"{"actions":[{"action":"click","ref":"e1"}]}"#, .unknownAction("click"))
        assertRejects(#"{"actions":["openApp"]}"#, .unknownAction("non-object"))
        // 旧格式的判别字段 type 不认（只认 action）
        assertRejects(#"{"actions":[{"type":"openApp","name":"Finder"}]}"#, .missingField(action: "?", field: "action"))
        assertRejects(#"{"actions":[{"name":"Finder"}]}"#, .missingField(action: "?", field: "action"))
        assertRejects(#"{"actions":[{"action":"openApp"}]}"#, .missingField(action: "openApp", field: "name"))
        assertRejects(#"{"actions":[{"action":"openApp","name":"  "}]}"#,
                      .missingField(action: "openApp", field: "name"))
        assertRejects(#"{"actions":[{"action":"openApp","name":3}]}"#, .badField(action: "openApp", field: "name"))
        assertRejects(#"{"actions":[{"action":"openURL","url":"not a url"}]}"#,
                      .badField(action: "openURL", field: "url"))
        assertRejects(#"{"actions":[{"action":"window","placement":"left"}]}"#,
                      .badField(action: "window", field: "placement"))
        assertRejects(#"{"actions":[{"action":"media","command":"stop"}]}"#,
                      .badField(action: "media", field: "command"))
        assertRejects(#"{"actions":[{"action":"media","command":"next","app":5}]}"#,
                      .badField(action: "media", field: "app"))
        assertRejects(#"{"actions":[{"action":"press","ref":"e99"}]}"#, .unknownRef("e99"))
        assertRejects(#"{"actions":[{"action":"setValue","ref":"e3"}]}"#,
                      .missingField(action: "setValue", field: "text"))
        assertRejects(#"{"actions":[{"action":"menu","path":["File","Export as PDF…"]}]}"#, .unknownMenu)
        assertRejects(#"{"actions":[{"action":"menu","path":[]}]}"#, .badField(action: "menu", field: "path"))
        assertRejects(#"{"actions":[{"action":"menu","path":"File > Open"}]}"#,
                      .badField(action: "menu", field: "path"))
        assertRejects(#"{"actions":[{"action":"shortcut","keys":"cmd+shift"}]}"#,
                      .badField(action: "shortcut", field: "keys"))
        assertRejects(#"{"actions":[{"action":"reminder","title":"x","due":"tomorrow 4pm"}]}"#, .badDate("due"))
        assertRejects(#"{"actions":[{"action":"calendarEvent","title":"x","start":"2026-12-21"}]}"#,
                      .badDate("start"))
        assertRejects(#"{"actions":[{"action":"calendarEvent","title":"x","start":"2026-12-21T10:00:00","end":"2026-12-21T09:00:00"}]}"#,
                      .badDate("end"))
        assertRejects(#"{"actions":[{"action":"press","ref":"e1"}]}"#, .needsScreen(action: "press"), snapshot: nil)
        assertRejects(#"{"actions":[{"action":"menu","path":["File","Open"]}]}"#, .needsScreen(action: "menu"),
                      snapshot: nil)
    }

    func testRejectsDisabledMenuItems() {
        var snapshot = PlanFixtures.finder
        snapshot.menuItems = [PlanFixtures.menu("File > Open", enabled: false)]
        assertRejects(#"{"actions":[{"action":"menu","path":["File","Open"]}]}"#, .unknownMenu, snapshot: snapshot)
    }

    func testRejectsARunawayPlanButLeavesTheStepCapToSafetyPolicy() throws {
        let nine = Array(repeating: #"{"action":"say","text":"x"}"#, count: 9).joined(separator: ",")
        XCTAssertEqual(try parse("{\"actions\":[\(nine)]}").count, 9)
        let many = Array(repeating: #"{"action":"say","text":"x"}"#, count: 40).joined(separator: ",")
        assertRejects("{\"actions\":[\(many)]}", .tooManyActions(40))
    }

    func testEveryParseErrorHasAOneSentenceMessage() {
        let errors: [PlanParseError] = [.emptyOutput, .notJSON, .trailingContent, .missingActions, .noActions,
                                        .tooManyActions(40), .unknownAction("x"),
                                        .missingField(action: "a", field: "b"), .badField(action: "a", field: "b"),
                                        .unknownRef("e1"), .unknownMenu, .badDate("due"), .needsScreen(action: "press")]
        for error in errors {
            XCTAssertFalse(error.message.isEmpty)
            XCTAssertFalse(error.message.contains("\n"))
            XCTAssertFalse(error.logTag.isEmpty)
        }
    }

    // MARK: - 多轮：done

    func testDoneFlag() throws {
        XCTAssertEqual(try PlanParser.parse(#"{"actions":[{"action":"say","text":"x"}],"done":false}"#,
                                            snapshot: finder).done, false)
        XCTAssertEqual(try PlanParser.parse(#"{"actions":[{"action":"say","text":"x"}],"done":true}"#,
                                            snapshot: finder).done, true)
        // 缺省 = true（旧的一次性行为；DeepSeek 的 json_object 不强制字段）
        XCTAssertEqual(try PlanParser.parse(#"{"actions":[{"action":"say","text":"x"}]}"#, snapshot: finder).done, true)
        XCTAssertEqual(try PlanParser.parse(#"{"actions":[{"action":"say","text":"x"}],"done":null}"#,
                                            snapshot: finder).done, true)
        // 只认真正的布尔：0 / 1 / "false" 都不算
        assertRejects(#"{"actions":[{"action":"say","text":"x"}],"done":0}"#, .badDone)
        assertRejects(#"{"actions":[{"action":"say","text":"x"}],"done":"false"}"#, .badDone)
        XCTAssertFalse(PlanParseError.badDone.message.isEmpty)
        // expectsAudio：缺省 false，只认布尔
        XCTAssertEqual(try PlanParser.parse(#"{"actions":[{"action":"say","text":"x"}]}"#, snapshot: finder).expectsAudio, false)
        XCTAssertEqual(try PlanParser.parse(#"{"actions":[{"action":"say","text":"x"}],"done":true,"expectsAudio":true}"#,
                                            snapshot: finder).expectsAudio, true)
        assertRejects(#"{"actions":[{"action":"say","text":"x"}],"expectsAudio":1}"#, .badDone)
    }

    func testEmptyActionsOnlyInLaterRounds() throws {
        assertRejects(#"{"actions":[],"done":true}"#, .noActions)
        let plan = try PlanParser.parse(#"{"actions":[],"done":true}"#, snapshot: finder, allowEmpty: true)
        XCTAssertEqual(plan, DesktopPlan(actions: [], done: true))
    }
}
