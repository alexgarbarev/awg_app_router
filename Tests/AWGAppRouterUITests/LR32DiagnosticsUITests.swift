import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-32: диагностика из GUI. Гейт селекторов v19 (не слать старому демону —
/// unrecognized selector роняет его), чекбокс «Подробные логи» в Настройках,
/// кнопка «Сохранить диагностику» в окне диагностики: без демона — честный
/// отказ и живой (не залипший) контрол.
final class LR32DiagnosticsUITests: XCTestCase {
    override class func setUp() {
        setenv("AWG_NO_DAEMON", "1", 1)
        TestSandbox.isolate()
    }

    // MARK: гейт v19

    func testSupportsV19() {
        XCTAssertTrue(DaemonClient.supportsV19(proto: appRouterProtocolVersion))
        XCTAssertFalse(DaemonClient.supportsV19(proto: "18"),
                       "старый демон: селектора setVerboseLogging у него нет — слать нельзя")
        XCTAssertFalse(DaemonClient.supportsV19(proto: "0"),
                       "неизвестный proto — тоже блок (урок L-1: не гадать)")
        XCTAssertFalse(DaemonClient.supportsV19(proto: nil), "протокол неизвестен — блок")
        XCTAssertEqual(appRouterProtocolVersion, "19",
                       "протокол поднят ради LR-32 — если упало, номер сдвинули без плана")
    }

    // MARK: команды без демона — быстрый честный отказ (никаких 120-с ожиданий)

    func testCommandsRefuseWithoutDaemon() {
        let exp1 = expectation(description: "setVerboseLogging")
        DaemonClient.shared.setVerboseLogging(true) { ok, msg in
            XCTAssertFalse(ok)
            XCTAssertTrue(msg.contains("не установлен"), msg)
            exp1.fulfill()
        }
        let exp2 = expectation(description: "exportDiagnostics")
        DaemonClient.shared.exportDiagnostics { ok, msg in
            XCTAssertFalse(ok)
            XCTAssertTrue(msg.contains("не установлен"), msg)
            exp2.fulfill()
        }
        wait(for: [exp1, exp2], timeout: 2)   // отказ синхронный, не по таймауту
    }

    // MARK: Настройки — чекбокс на месте и подписан

    func testSettingsWindowHasVerboseCheck() {
        _ = NSApplication.shared
        SettingsWindow.shared.build()
        let content = SettingsWindow.shared.window.contentView!
        let check = content.descendantMarked("settings-verbose") as? NSButton
        XCTAssertNotNil(check, "галка подробных логов не собрана")
        XCTAssertEqual(check?.title, "Подробные логи (для диагностики)")
        XCTAssertNotNil(check?.action, "галка без обработчика — декорация")
    }

    // MARK: Окно диагностики — кнопка + отказ без демона не залипает

    func testDiagnosticsWindowExportButtonFailsCleanly() {
        _ = NSApplication.shared
        DiagnosticsWindow.shared.build()
        let content = DiagnosticsWindow.shared.window.contentView!
        let btn = content.descendantMarked("diag-export") as? NSButton
        XCTAssertNotNil(btn, "кнопка «Сохранить диагностику» не собрана")
        DiagnosticsWindow.shared.saveDiagnostics()
        // AWG_NO_DAEMON: отказ приходит на том же вызове — кнопка ожила,
        // в журнале окна — строка «НЕ сохранено» (не фантомный успех)
        XCTAssertTrue(btn!.isEnabled, "кнопка залипла выключенной после отказа")
        XCTAssertEqual(btn!.title, "💾 Сохранить диагностику")
        let tv = content.descendantMarked("diag-text") as? NSTextView
        let shown = tv?.string ?? ""
        XCTAssertTrue(shown.contains("НЕ сохранено"),
                      "отказ не попал в окно: «\(shown.suffix(200))»")
    }
}
