import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-24 (хвост RCA 01.12): цикл подтверждения установки считал успехом
/// ответ ЛЮБОГО демона. Старый демон отвечает так же охотно — при провале
/// установки (codesign, карантин) UI рапортовал «демон установлен и запущен»,
/// а баннер «устарел» возвращался через секунду. Подтверждением считается
/// только демон, проходящий гейт minDaemonVersion (бандловый = ровно min,
/// инвариант VersionGateTests).
final class DaemonInstallConfirmationTests: XCTestCase {

    func testOldDaemonDoesNotConfirmInstall() {
        let stale = DaemonState(daemonVersion: "0.9.0")
        XCTAssertFalse(DaemonClient.installConfirmed(fresh: stale),
            "ответ старого демона — не доказательство переустановки")
    }

    func testSilentDaemonDoesNotConfirmInstall() {
        // nil / пустая версия (доисторический демон без поля) — не подтверждение
        XCTAssertFalse(DaemonClient.installConfirmed(fresh: nil))
        XCTAssertFalse(DaemonClient.installConfirmed(fresh: DaemonState(daemonVersion: "")))
    }

    func testBundledDaemonConfirmsInstall() {
        // демону из бандла GUI верить ОБЯЗАН (иначе «Обновить демон» вечно
        // «падает» на успешно установленном демоне)
        XCTAssertTrue(DaemonClient.installConfirmed(fresh: DaemonState(daemonVersion: daemonVersion)))
    }
}
