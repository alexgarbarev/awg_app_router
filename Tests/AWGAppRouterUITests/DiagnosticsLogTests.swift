import XCTest
@testable import AWGAppRouterUI

/// gui-лог диагностики: вместо фантомного gui-watchdog.log (писателя файла не
/// существовало ни в одной версии — пользовательский баг 30.11) читается
/// настоящий unified log наших процессов.
final class DiagnosticsLogTests: XCTestCase {
    func testShowCommandFiltersToOurProcessAndPrefix() {
        let cmd = DiagnosticsWindow.unifiedLogCommand(span: "30m")
        XCTAssertEqual(cmd.path, "/usr/bin/log")
        XCTAssertEqual(cmd.args.first, "show")
        XCTAssertTrue(cmd.args.contains("30m"))
        let predicate = cmd.args[safeIndex: cmd.args.firstIndex(of: "--predicate").map { $0 + 1 }] ?? ""
        XCTAssertTrue(predicate.contains("AWGAppRouter"), predicate)
        // без фильтра по префиксу в срез лезет системный шум процесса
        XCTAssertTrue(predicate.contains("eventMessage CONTAINS"), predicate)
    }

    func testStreamCommandIsLive() {
        let cmd = DiagnosticsWindow.unifiedLogCommand()
        XCTAssertEqual(cmd.args.first, "stream")
        XCTAssertFalse(cmd.args.contains("--last"))
    }
}

private extension Array {
    subscript(safeIndex i: Int?) -> Element? {
        guard let i, indices.contains(i) else { return nil }
        return self[i]
    }
}
