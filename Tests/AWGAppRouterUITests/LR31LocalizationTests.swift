import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-31: локализация GUI через NSLocalizedString. Инварианты:
/// 1) КЛЮЧ = русская литерала. В xctest-бандле Localizable.strings нет —
///    fallback возвращает сам ключ, поэтому старые тесты (сравнения строк)
///    зелёные без правок, а русская таблица — только точка редактирования
///    формулировок без касания кода.
/// 2) Намерение connectToggled — из СОСТОЯНИЯ сервера, не из заголовка
///    кнопки: прежнее `sender.title == "Подключить"` умерло бы на английском.
final class LR31LocalizationTests: XCTestCase {
    override class func setUp() {
        setenv("AWG_NO_DAEMON", "1", 1)
        TestSandbox.isolate()
        TestSandbox.resetStore()
    }

    private let conf = """
    [Interface]
    PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
    Address = 10.66.0.2/32
    DNS = 172.29.172.254
    MTU = 1420

    [Peer]
    PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
    PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
    Endpoint = 192.0.2.10:31101
    PersistentKeepalive = 25
    """

    // MARK: 1 — ключ = литерал (fallback в тестовой среде)

    func testKeyIsLiteralFallback() {
        // ни один из переведённых ключей не должен менять текст «на всякий
        // случай»: без таблицы NSLocalizedString обязан возвращать ключ
        XCTAssertEqual(NSLocalizedString("Подключить", comment: ""), "Подключить")
        XCTAssertEqual(NSLocalizedString("пуст", comment: ""), "пуст")
        XCTAssertEqual(NSLocalizedString("желаемый выбор из настроек; демон ещё не сообщил фактический маршрут",
                                         comment: ""),
                       "желаемый выбор из настроек; демон ещё не сообщил фактический маршрут")
    }

    func testFormatKeysStayRussianAfterConversion() {
        // интерполированные статусы переведены в String(format:) — на русской
        // базе результат обязан совпасть с прежней дословной склейкой
        // 21.12: лампочка приезжает аргументом %1$@ — иконка больше не зашита
        // в ключ, её считает statusLamp по фазам снимка
        let key = "%1$@ %2$d/%3$d серверов live · %4$d/%5$d приложений в туннеле · tun %6$@"
        XCTAssertEqual(String(format: NSLocalizedString(key, comment: ""), "🟢", 2, 3, 1, 4, "✓"),
                       "🟢 2/3 серверов live · 1/4 приложений в туннеле · tun ✓")
        XCTAssertEqual(String(format: NSLocalizedString(key, comment: ""), "🔴", 0, 1, 0, 4, "✗"),
                       "🔴 0/1 серверов live · 0/4 приложений в туннеле · tun ✗")
        let tree = "Для CLI совпадение по имени бинаря: любой предок или сам процесс с basename «%1@»."
        XCTAssertEqual(String(format: NSLocalizedString(tree, comment: ""), "curl"),
                       "Для CLI совпадение по имени бинаря: любой предок или сам процесс с basename «curl».")
    }

    // MARK: 2 — намерение из состояния, не из заголовка

    func testConnectIntentFromStateNotTitle() throws {
        _ = NSApplication.shared
        let store = Store.shared
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lr31-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Тест.conf")
        try conf.write(to: url, atomically: true, encoding: .utf8)
        _ = try store.importServer(from: url)
        store.setServerEnabled(store.servers[0].id, false)
        defer { for s in store.servers { store.removeServer(id: s.id) } }

        let vc = MainViewController()
        _ = NSWindow(contentViewController: vc)   // грузим view (vc.view)
        let fake = NSButton()
        fake.tag = 0
        fake.title = "╳╳╳ заголовок-обманка ╳╳╳"   // заголовок намеренно бессмысленный

        XCTAssertFalse(store.servers[0].enabled)
        vc.perform(Selector(("connectToggled:")), with: fake)
        XCTAssertTrue(store.servers[0].enabled,
                      "первый клик по выключенному серверу обязан ВКЛЮЧАТЬ, чего бы "
                      + "ни гласил title (LR-31: намерение из состояния)")

        vc.perform(Selector(("connectToggled:")), with: fake)
        XCTAssertFalse(store.servers[0].enabled,
                       "повторный клик — выключать; title тот же, состояние — нет")
    }
}
