import XCTest
import AppKit
@testable import MicType

final class ExternalAppMemoryTests: XCTestCase {

    /// 2026-12-15 真机：weak 存的 App 转手就没了，mictype://operate 拿到的目标永远是 nil
    func testKeepsTheAppAfterTheCallerDropsIt() throws {
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        else { throw XCTSkip("Finder 没在跑") }
        let pid = finder.processIdentifier
        let memory = ExternalAppMemory(ownPID: -1)
        autoreleasepool {
            // 新建的实例，和激活通知里的一样没有别人持有
            memory.note(NSRunningApplication(processIdentifier: pid))
        }
        XCTAssertEqual(memory.app?.processIdentifier, pid)
    }

    func testIgnoresSelfAndNil() {
        let own = ProcessInfo.processInfo.processIdentifier
        let memory = ExternalAppMemory(ownPID: own)
        memory.note(nil)
        memory.note(NSRunningApplication(processIdentifier: own))
        XCTAssertNil(memory.app, "MicType 自己不算「别的 App」")
    }
}
