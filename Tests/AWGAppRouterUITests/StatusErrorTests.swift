import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// F-10 (ревью-раунд 2, точечное): отложенный apply (коалесинг) отвечает GUI
/// «изменения применятся через мгновение», а фейлится уже асинхронно — в
/// lastError. При running ошибка обязана быть видна в строке статуса,
/// иначе GUI рапортует тихое «всё хорошо» при мёртвом применении.
final class StatusErrorTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private func statusString(_ vc: MainViewController) -> String {
        (vc.view.descendantMarked("status") as? NSTextField)?.stringValue ?? ""
    }

    func testRunningErrorIsVisibleInStatusBar() {
        _ = NSApplication.shared
        let vc = MainViewController()
        vc.applyStatus(DaemonState(mode: .running, boxRunning: true, tunUp: true,
                                   lastError: "конфиг: ядро отвергли"))
        let s = statusString(vc)
        XCTAssertTrue(s.contains("⚠"), "ошибка спрятана: «\(s)»")
        XCTAssertTrue(s.contains("ядро отвергли"), "нет текста ошибки: «\(s)»")
    }

    func testFullErrorInToolTip() {
        // строка усекается — полный текст ОБЯЗАН читаться в тултипе (скриншот 30.11)
        _ = NSApplication.shared
        let vc = MainViewController()
        let long = "конфиг: ядро отвергло конфиг: " + String(repeating: "детали ", count: 30)
        vc.applyStatus(DaemonState(mode: .running, boxRunning: true, tunUp: true, lastError: long))
        let label = vc.view.descendantMarked("status") as? NSTextField
        XCTAssertEqual(label?.toolTip, long, "полный текст ошибки недоступен в UI")
    }

    func testToolTipClearedWithError() {
        _ = NSApplication.shared
        let vc = MainViewController()
        vc.applyStatus(DaemonState(mode: .running, boxRunning: true, tunUp: true,
                                   lastError: "сбой"))
        vc.applyStatus(DaemonState(mode: .running, boxRunning: true, tunUp: true))
        let label = vc.view.descendantMarked("status") as? NSTextField
        XCTAssertNil(label?.toolTip)
    }

    func testOffErrorReplacesLineEntirely() {
        _ = NSApplication.shared
        let vc = MainViewController()
        vc.applyStatus(DaemonState(mode: .off, lastError: "печать: отказ"))
        XCTAssertTrue(statusString(vc).contains("печать: отказ"))
    }

    func testNoErrorNoWarningMark() {
        _ = NSApplication.shared
        let vc = MainViewController()
        vc.applyStatus(DaemonState(mode: .running, boxRunning: true, tunUp: true))
        XCTAssertFalse(statusString(vc).contains("⚠"))
    }
}
