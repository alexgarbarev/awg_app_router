import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-23 (опасность, найденная при LR-19): тесты GUI трогают БОЕВОЙ демон.
/// DaemonClient стучится по Mach-имени «com.awgapprouter.daemon» — из тест-
/// процесса это достижимо, а daemonInstalled() смотрит на реальный путь
/// /usr/local/… и на машине разработчика возвращает true. Значит любой тест,
/// дёргающий обработчик с syncNow (выбор в dropdown, тумбла…), пушает
/// песочные фикстуры в живой демон и пересобирает ему конфиг. Песочница HOME
/// от этого не спасает — XPC мимо файлов.
final class DaemonIsolationTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    /// в тестовом процессе демона «нет» независимо от того, установлен ли он
    /// на машине (файл на диске есть — а признан мёртвым обязан быть)
    func testDaemonNotInstalledUnderTest() {
        XCTAssertFalse(DaemonClient.shared.daemonInstalled(),
            "тесты подключатся к живому демону и зальют в него фикстуки: \("/usr/local/lib/awgapprouter/awgapprouterd")")
    }

    /// read-only выключатель тоже честный: status обязан вернуть nil,
    /// а не живой снимок (проверка без записи — сам этот тест ничего не пушит)
    func testStatusPullReturnsNilUnderTest() {
        let exp = expectation(description: "status")
        var snap: DaemonState? = DaemonState() // предположим «ответил», пусть повесится
        DaemonClient.shared.status { s in
            snap = s
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
        XCTAssertNil(snap, "из-под тестов пришёл снимок настоящего демона — пуш тоже пройдёт")
    }
}
