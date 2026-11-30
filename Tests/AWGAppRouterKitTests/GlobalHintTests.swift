import XCTest
@testable import AWGAppRouterKit

/// Таблица истинности подсказки «Остальной трафик» (урок ручного теста 30.11:
/// слова UI обязаны совпадать с состоянием демона — каждый ряд проверяется).
final class GlobalHintTests: XCTestCase {
    func hint(mode: TunnelMode = .running, choice: String, actual: String,
              name: String = "mobbiz", phase: ServerPhase? = .up,
              actualName: String? = nil) -> (String, GlobalHintTone) {
        GlobalHint.text(mode: mode, choice: choice, actual: actual,
                        serverName: name, serverPhase: phase, actualName: actualName)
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

    // MARK: инцидент 30.11 — выбор НЕ применён (ядро живёт старым конфигом)

    func testDirectChosenButStaleTunnelIsDanger() {
        // выбрали «Напрямую», а ядро из-за отвергнутого конфига всё ещё srv-1
        let (t, tone) = hint(choice: "direct", actual: "srv-1", actualName: "mobbiz")
        XCTAssertEqual(tone, .danger)
        XCTAssertTrue(t.contains("не примен"), t)
        XCTAssertTrue(t.contains("mobbiz"), t)     // обязан назвать, ЧТО фактически
        XCTAssertFalse(t.contains("DNS роутера"), t) // ложный «напрямую» недопустим
    }

    func testServerChosenButStaleOtherServerIsDanger() {
        // выбрали wpn3, применяются не дали — фактически всё ещё mobbiz
        let (t, tone) = hint(choice: "srv-2", actual: "srv-1", name: "wpn3",
                             actualName: "mobbiz")
        XCTAssertEqual(tone, .danger)
        XCTAssertTrue(t.contains("не примен"), t)
        XCTAssertTrue(t.contains("mobbiz"), t)
    }

    func testStaleMismatchNotFiredInOffMode() {
        // в off ядро лежит по-настоящему: actual пустой/старый — не «поломка»,
        // а обещание будущего (есть отдельная строка testOffModePromiseNotLie)
        let (t, tone) = hint(mode: .off, choice: "srv-1", actual: "", actualName: nil)
        XCTAssertNotEqual(tone, .danger)
        XCTAssertTrue(t.contains("ядро выключено"), t)
    }

    func testEmptyActualNotTreatedAsMismatch() {
        // ядро молчит (пустой actual) — «туннель поднимается», не красная паника
        let (t, tone) = hint(choice: "direct", actual: "")
        XCTAssertNotEqual(tone, .danger)
        XCTAssertTrue(t.contains("Напрямую".lowercased()) || t.contains("напрямую"), t)
    }
}
