import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-33 (замер видео 02.12, кадры 62–201): «красная авария» ~4 с при ШТАТНОМ
/// переключении «остального трафика» состояла из трёх вранья мест — цвет
/// статусной строки (4-секундный flashStatus переживал здоровые снимки, т.к.
/// applyStatus текст менял, а цвет нет), красный «не применён» в pending-окне
/// и шапка «остальное через туннель» при фактическом actual == "direct".
/// Каждая ложь прибита отдельным тестом; добивает их оракул ui-probe.
final class PendingSwitchTruthTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate(); TestSandbox.resetStore() }

    private func makeVC() -> MainViewController {
        _ = NSApplication.shared
        let vc = MainViewController()
        _ = vc.view                       // все контролы созданы
        return vc
    }

    private func statusString(_ vc: MainViewController) -> String {
        (vc.view.descendantMarked("status") as? NSTextField)?.stringValue ?? ""
    }

    private func snap(_ g: Int, choice: String, actual: String) -> DaemonState {
        DaemonState(generation: g, bootID: "lr33", boxRunning: true, tunUp: true,
                    servers: [ServerState(id: "srv-1", name: "Альфа",
                                          enabled: true, phase: .up)],
                    globalChoice: choice, globalActual: actual)
    }

    // ——— шапка не врёт про direct ———

    func testHeaderHonestAboutDirectWithoutPending() {
        let vc = makeVC()
        vc.applyStatus(snap(1, choice: "srv-1", actual: "direct"))
        let line = statusString(vc)
        XCTAssertFalse(line.contains("остальное через туннель"),
                       "шапка утверждает туннель при actual==direct: «\(line)»")
        XCTAssertTrue(line.contains("напрямую"), "правда о direct не названа: «\(line)»")
    }

    func testHeaderPendingDirectStillHonest() {
        let vc = makeVC()
        vc.applyStatus(snap(1, choice: "srv-1", actual: "direct"))
        vc.startPoll(serverIDs: [], timeout: 25) { _ in false }
        defer { vc.stopPoll() }
        vc.applyStatus(snap(2, choice: "srv-1", actual: "direct"))
        let line = statusString(vc)
        XCTAssertFalse(line.contains("остальное через туннель"), "«\(line)»")
        XCTAssertTrue(line.contains("ещё напрямую"),
                      "pending-состояние не названо: «\(line)»")
        XCTAssertTrue(line.hasPrefix("⏳ переключаю"),
                      "глобальное переключение обязано называться переключением: «\(line)»")
    }

    // ——— подсказка строки в pending: ⏳, а не красное «не применён» ———

    func testHintPendingSwitchIsNotDangerText() {
        let vc = makeVC()
        vc.applyStatus(snap(1, choice: "srv-1", actual: "direct"))
        XCTAssertTrue(vc.globalRowProbe.hint.contains("не примен"),
                      "без pending подсказка обязана предупреждать: «\(vc.globalRowProbe.hint)»")
        vc.startPoll(serverIDs: [], timeout: 25) { _ in false }
        defer { vc.stopPoll() }
        vc.applyStatus(snap(2, choice: "srv-1", actual: "direct"))
        let hint = vc.globalRowProbe.hint
        XCTAssertTrue(hint.contains("⏳"), "pending-окно не отличается: «\(hint)»")
        XCTAssertFalse(hint.contains("не примен"),
                       "красная паника при штатном клике: «\(hint)»")
    }

    func testHintAfterPendingMismatchReturnsToDanger() {
        let vc = makeVC()
        vc.applyStatus(snap(1, choice: "srv-1", actual: "direct"))
        vc.startPoll(serverIDs: [], timeout: 25) { _ in false }
        vc.applyStatus(snap(2, choice: "srv-1", actual: "direct"))
        XCTAssertFalse(vc.globalRowProbe.hint.contains("не примен"))
        vc.stopPoll()   // ожидание кончилось, рассогласование осталось — красное возвращается
        vc.applyStatus(snap(3, choice: "srv-1", actual: "direct"))
        XCTAssertTrue(vc.globalRowProbe.hint.contains("не примен"),
                      "неразрешённое расхождение нельзя прятать: «\(vc.globalRowProbe.hint)»")
    }

    // ——— цвет — часть строки: вспышка живёт до дедлайна и не переживает его ———

    func testHealthySnapshotPaintsNeutral() {
        let vc = makeVC()
        vc.applyStatus(snap(1, choice: "direct", actual: "direct"))
        XCTAssertEqual(vc.statusLineProbe.color, .secondaryLabelColor,
                       "здоровый снимок обязан рисовать нейтральный цвет")
    }

    func testDangerFlashSurvivesSnapshotsUntilDeadline() {
        let vc = makeVC()
        vc.applyStatus(snap(1, choice: "direct", actual: "direct"))
        vc.flashStatus("авария-тест", tone: .danger, duration: 60)
        XCTAssertEqual(vc.statusLineProbe.text, "авария-тест")
        XCTAssertEqual(vc.statusLineProbe.color, .systemRed)
        // раньше снимок тихо стирал ТЕКСТ ошибки, оставляя красный цвет —
        // теперь вспышка перекрывает снимок целиком до своего дедлайна
        vc.applyStatus(snap(2, choice: "direct", actual: "direct"))
        XCTAssertEqual(vc.statusLineProbe.text, "авария-тест", "текст вспышки стёрт досрочно")
        XCTAssertEqual(vc.statusLineProbe.color, .systemRed)
    }

    func testExpiredFlashLeavesNoPhantom() {
        let vc = makeVC()
        vc.applyStatus(snap(1, choice: "direct", actual: "direct"))
        vc.flashStatus("уже просрочено", tone: .danger, duration: -1)  // дедлайн прошёл
        vc.applyStatus(snap(2, choice: "direct", actual: "direct"))
        XCTAssertNotEqual(vc.statusLineProbe.color, .systemRed,
                          "фантомный красный: вспышка мертва, цвет остался")
        XCTAssertFalse(vc.statusLineProbe.text.contains("просрочено"))
    }

    func testWarningFlashIsNotRed() {
        let vc = makeVC()
        vc.applyStatus(snap(1, choice: "direct", actual: "direct"))
        vc.flashStatus("штатное переключение…", tone: .warning, duration: 60)
        XCTAssertEqual(vc.statusLineProbe.color, .systemOrange,
                       "pending-подсказки запрещено красить красным (LR-33)")
        vc.flashStatus("обычная подсказка", tone: .neutral, duration: 60)
        XCTAssertEqual(vc.statusLineProbe.color, .secondaryLabelColor)
    }
}
