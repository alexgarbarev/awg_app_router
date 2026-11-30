import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// U-5 (скриншот 30.11): длинная ошибка статуса растягивала окно диагностики
/// под свою ширину — уменьшить окно было невозможно. Рецепт как в главном
/// окне: метки со сопротивлением сжатию ≈ 0 + ошибка отдельной строкой.
final class DiagnosticsLayoutTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    func testStateLinesSeparatesErrorFromStatus() {
        let s = DaemonState(mode: .running, boxRunning: true, tunUp: true,
                            lastError: "конфиг: ядро отвергло конфиг: FATAL initialize endpoint")
        let lines = DiagnosticsWindow.stateLines(s)
        XCTAssertFalse(lines.main.contains("ошибка"), "ошибка вползла в строку статуса: \(lines.main)")
        XCTAssertTrue(lines.error.contains("FATAL initialize endpoint"), lines.error)
        XCTAssertTrue(DiagnosticsWindow.stateLines(DaemonState(mode: .off)).error.isEmpty)
    }

    func testLabelsYieldToWindowWidth() {
        _ = NSApplication.shared
        DiagnosticsWindow.shared.build()
        let content = DiagnosticsWindow.shared.window.contentView!
        let state = content.descendantMarked("diag-state") as? NSTextField
        let err = content.descendantMarked("diag-error") as? NSTextField
        XCTAssertNotNil(state, "нет метки статуса diag-state")
        XCTAssertNotNil(err, "нет отдельной метки ошибки diag-error")
        // 750 (default label) растягивало окно; теперь метки «отдают» ширину
        XCTAssertLessThan(state!.contentCompressionResistancePriority(for: .horizontal).rawValue,
                          100, "метка статуса снова диктует ширину окна")
        XCTAssertLessThan(err!.contentCompressionResistancePriority(for: .horizontal).rawValue,
                          100, "метка ошибки снова диктует ширину окна")
        XCTAssertEqual(err?.cell?.wraps, true, "ошибка не переносится — снова одна длинная строка")
    }
}
