import XCTest
@testable import AWGAppRouterKit

/// Таблица истинности подсказки «Остальной трафик» (урок ручного теста 30.11:
/// слова UI обязаны совпадать с состоянием демона — каждый ряд проверяется).
final class GlobalHintTests: XCTestCase {
    func hint(mode: TunnelMode = .running, choice: String, actual: String,
              name: String = "mobbiz", phase: ServerPhase? = .up) -> (String, GlobalHintTone) {
        GlobalHint.text(mode: mode, choice: choice, actual: actual,
                        serverName: name, serverPhase: phase)
    }

    func testDirectIsCalmRouterMode() {
        let (t, tone) = hint(choice: "direct", actual: "direct")
        XCTAssertEqual(tone, .neutral)
        XCTAssertTrue(t.contains("DNS роутера"), t)
        XCTAssertTrue(t.contains("zapret"), t)
    }

    func testOffModePromiseNotLie() {
        // в тюрьме/off ядро лежит — обещаем будущее, а не рисуем работу
        let (t, tone) = hint(mode: .off, choice: "srv-1", actual: "srv-1")
        XCTAssertEqual(tone, .neutral)
        XCTAssertTrue(t.contains("ядро выключено"), t)
        XCTAssertTrue(t.contains("при включении защиты"), t)
    }

    func testBlockIsSilenceDanger() {
        let (t, tone) = hint(choice: "srv-1", actual: "block", phase: .off)
        XCTAssertEqual(tone, .danger)
        XCTAssertTrue(t.contains("МОЛЧИТ"), t)
        XCTAssertTrue(t.contains("Напрямую"), t)   // побег обязан быть назван
    }

    func testRisingIsWarning() {
        let (t, tone) = hint(choice: "srv-1", actual: "", phase: nil)
        XCTAssertEqual(tone, .warning)
        XCTAssertTrue(t.contains("поднимается"), t)
    }

    func testDeadServerWarnsWithEscape() {
        let (t, tone) = hint(choice: "srv-1", actual: "srv-1", phase: .down)
        XCTAssertEqual(tone, .warning)
        XCTAssertTrue(t.contains("не отвечает"), t)
        XCTAssertTrue(t.contains("Напрямую"), t)
    }

    func testLiveServerFactsOnly() {
        let (t, tone) = hint(choice: "srv-1", actual: "srv-1", phase: .up)
        XCTAssertEqual(tone, .neutral)
        XCTAssertTrue(t.contains("DNS — сервера"), t)
        XCTAssertTrue(t.contains("локальная сеть — напрямую"), t)
        XCTAssertFalse(t.contains("МОЛЧИТ"), t)
    }

    func testRemovedServerUsesItsName() {
        let (t, _) = hint(choice: "srv-9", actual: "block", name: "удалённый сервер", phase: nil)
        XCTAssertTrue(t.contains("«удалённый сервер»"), t)
    }
}
