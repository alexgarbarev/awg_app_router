import XCTest
@testable import AWGAppRouterUI

/// LR-14: «gui (unified)» был фантомом — на macOS 26 NSLog в unified log не
/// попадает (проверено экспериментально), секция всегда печатала «0 строк».
/// diagnostic-контракт теперь: gui-секция читает НАШ файловый journal
/// (тот же timestampFilter-формат, что и лог демона) — историей (readTail)
/// и живьём (tail -F), без /usr/bin/log вовсе.
final class DiagnosticsLogTests: XCTestCase {
    func testGuiSourceIsOurOwnJournal() {
        XCTAssertEqual(DiagnosticsWindow.journalPath, GuiLog.path,
                       "Диагностика обязана читать ровно тот файл, который пишет GUI")
    }

    func testLiveStreamIsPlainTailFollow() {
        let cmd = DiagnosticsWindow.tailCommand(DiagnosticsWindow.journalPath)
        XCTAssertEqual(cmd.path, "/usr/bin/tail")
        XCTAssertEqual(cmd.args, ["-F", DiagnosticsWindow.journalPath])
    }
}
