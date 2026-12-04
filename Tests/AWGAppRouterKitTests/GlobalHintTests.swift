import XCTest
@testable import AWGAppRouterKit

/// Таблица истинности подсказки «Остальной трафик» (урок ручного теста 30.11:
/// слова UI обязаны совпадать с состоянием демона — каждый ряд проверяется).
final class GlobalHintTests: XCTestCase {
    func hint(mode: TunnelMode = .running, choice: String, actual: String,
              name: String = "Альфа", phase: ServerPhase? = .up,
              actualName: String? = nil) -> (String, GlobalHintTone) {
        GlobalHint.text(mode: mode, choice: choice, actual: actual,
                        serverName: name, serverPhase: phase, actualName: actualName)
    }

    func testDirectIsCalmMode() {
        let (t, tone) = hint(choice: "direct", actual: "direct")
        XCTAssertEqual(tone, .neutral)
        XCTAssertTrue(t.contains("обычный режим"), t)
        XCTAssertTrue(t.contains("без туннеля"), t)
        XCTAssertFalse(t.contains("zapret"), t)
        XCTAssertFalse(t.contains("hydra"), t)
        XCTAssertFalse(t.contains("DNS"), t)
    }

    func testOffModePromiseNotLie() {
        // в тюрьме/off ядро лежит — обещаем будущее, а не рисуем работу
        let (t, tone) = hint(mode: .off, choice: "srv-1", actual: "srv-1")
        XCTAssertEqual(tone, .neutral)
        XCTAssertTrue(t.contains("ядро выключено"), t)
        XCTAssertTrue(t.contains("при включении защиты"), t)
    }

    func testBlockIsBlockedDanger() {
        let (t, tone) = hint(choice: "srv-1", actual: "block", phase: .off)
        XCTAssertEqual(tone, .danger)
        XCTAssertTrue(t.contains("заблокирован"), t)
        XCTAssertTrue(t.contains("Напрямую"), t)   // выход обязан быть назван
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
        XCTAssertTrue(t.contains("DNS через сервер"), t)
        XCTAssertTrue(t.contains("локальная сеть — напрямую"), t)
        XCTAssertFalse(t.contains("заблокирован"), t)
    }

    func testRemovedServerUsesItsName() {
        let (t, _) = hint(choice: "srv-9", actual: "block", name: "удалённый сервер", phase: nil)
        XCTAssertTrue(t.contains("«удалённый сервер»"), t)
    }

    // MARK: инцидент 30.11 — выбор НЕ применён (ядро живёт старым конфигом)

    func testDirectChosenButStaleTunnelIsDanger() {
        // выбрали «Напрямую», а ядро из-за отвергнутого конфига всё ещё srv-1
        let (t, tone) = hint(choice: "direct", actual: "srv-1", actualName: "Альфа")
        XCTAssertEqual(tone, .danger)
        XCTAssertTrue(t.contains("не примен"), t)
        XCTAssertTrue(t.contains("Альфа"), t)     // обязан назвать, ЧТО фактически
        XCTAssertFalse(t.contains("обычный режим"), t) // ложный «напрямую» недопустим
    }

    func testServerChosenButStaleOtherServerIsDanger() {
        // выбрали Бета, применяются не дали — фактически всё ещё Альфа
        let (t, tone) = hint(choice: "srv-2", actual: "srv-1", name: "Бета",
                             actualName: "Альфа")
        XCTAssertEqual(tone, .danger)
        XCTAssertTrue(t.contains("не примен"), t)
        XCTAssertTrue(t.contains("Альфа"), t)
    }

    func testStaleMismatchNotFiredInOffMode() {
        // в off ядро лежит по-настоящему: actual пустой/старый — не «поломка»,
        // а обещание будущего (есть отдельная строка testOffModePromiseNotLie)
        let (t, tone) = hint(mode: .off, choice: "srv-1", actual: "", actualName: nil)
        XCTAssertNotEqual(tone, .danger)
        XCTAssertTrue(t.contains("ядро выключено"), t)
    }

    func testEmptyActualNotTreatedAsMismatch() {
        // ядро молчит (пустой actual), но выбран прямой режим — не красная паника
        let (t, tone) = hint(choice: "direct", actual: "")
        XCTAssertNotEqual(tone, .danger)
        XCTAssertTrue(t.contains("напрямую"), t)
        XCTAssertTrue(t.contains("обычный режим"), t)
    }

    // MARK: - LR-33: окно переключения (pending) не имеет права кричать красным

    func testPendingTunnelSwitchIsNotDanger() {
        // щёлкнули «через Альфу», ядро ещё напрямую — это процесс, не авария
        // (кадры 62–91 видео 02.12: красный «не применён» висел при ШТАТНОМ клике)
        let (t, tone) = GlobalHint.text(mode: .running, choice: "srv-1", actual: "direct",
                                        serverName: "Альфа", serverPhase: .up,
                                        pending: true)
        XCTAssertEqual(tone, .warning, t)
        XCTAssertTrue(t.contains("⏳"), t)
        XCTAssertTrue(t.contains("Альфа"), t)      // цель переключения обязана быть названа
        XCTAssertFalse(t.contains("не примен"), t) // «не применён» — провал, не ожидание
        XCTAssertFalse(t.contains("Нажмите"), t)   // и тем более «нажмите ⟳» в штатном окне
    }

    func testPendingServerToServerIsNotDanger() {
        let (t, tone) = GlobalHint.text(mode: .running, choice: "srv-2", actual: "srv-1",
                                        serverName: "Бета", serverPhase: .up,
                                        actualName: "Альфа", pending: true)
        XCTAssertEqual(tone, .warning, t)
        XCTAssertTrue(t.contains("⏳"), t)
        XCTAssertTrue(t.contains("Бета"), t)
        XCTAssertFalse(t.contains("не примен"), t)
    }

    func testPendingBackToDirectIsNotDanger() {
        // обратное переключение «Напрямую», фактически ещё через Альфу
        let (t, tone) = GlobalHint.text(mode: .running, choice: "direct", actual: "srv-1",
                                        serverName: "Напрямую", serverPhase: nil,
                                        actualName: "Альфа", pending: true)
        XCTAssertEqual(tone, .warning, t)
        XCTAssertTrue(t.contains("⏳"), t)
        XCTAssertTrue(t.contains("Напрямую"), t)
        XCTAssertFalse(t.contains("не примен"), t)
    }

    func testPendingDoesNotInventProblemsWhenAgreed() {
        // выбор уже сошёлся с фактом — pending не должен добавлять «⏳» туда,
        // где показывать нечего (обычная нейтральная строка)
        let (t, tone) = GlobalHint.text(mode: .running, choice: "srv-1", actual: "srv-1",
                                        serverName: "Альфа", serverPhase: .up,
                                        pending: true)
        XCTAssertEqual(tone, .neutral, t)
        XCTAssertFalse(t.contains("⏳"), t)
    }
}
