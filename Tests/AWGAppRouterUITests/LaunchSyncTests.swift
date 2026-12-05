import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// Инцидент 30.11: перезапуск GUI НЕ высылал демону полную синхронизацию —
/// демон жил старым servers.json, ядро — старым конфигом, а UI показывал
/// новые выборы пользователя («direct» выбран, трафик идёт через «Альфу»).
/// Первый полученный снимок демона обязан ровно один раз триггерить полный
/// sync состояния GUI → демон.
final class LaunchSyncTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private func makeVC() -> (MainViewController, NSWindow) {
        _ = NSApplication.shared
        let vc = MainViewController()
        let win = NSWindow(contentViewController: vc)   // грузит view, как в проде
        return (vc, win)
    }

    func testCorruptElementDoesNotZeroWholeArray() throws {
        // U-5 (аудит 05.12): прежний (try? decode([AppRule].self)) ?? [] при
        // строгом init элемента: один битый объект обнулял ВЕСЬ массив —
        // инцидент R2-3 на грануляции элемента. Живые записи обязаны
        // пережить мусорного соседа
        TestSandbox.isolate(); TestSandbox.resetStore()
        let good = AppRule(name: "Живой", path: "/usr/bin/true",
                           includeChildren: false, isCLI: true)
        let goodJSON = String(data: try JSONEncoder().encode(good), encoding: .utf8) ?? "{}"
        // подпись «нашей модели» обязательна: isLiveState требует keys apps+servers
        // (R2-3/R3-9) — иначе файл классифицируется как чужой и эвакуируется
        let json = "{\"apps\":[{\"name\":\"Сломанный\"},\(goodJSON)],\"servers\":[],\"lists\":[],\"globalChoice\":\"direct\"}"
        try json.write(to: Store.shared.stateURL, atomically: true, encoding: .utf8)
        Store.shared.reload()
        XCTAssertEqual(Store.shared.apps.count, 1, "битый элемент выпадает, валидный остаётся")
        XCTAssertEqual(Store.shared.apps.first?.name, "Живой")
    }

    func testScalarGarbageDoesNotTruncateTail() throws {
        // F-04 (ревью прогон №14): первый фикс tolerant ел только словарный
        // мусор — скаляр/массив посередине валился в break и ТЕРЯЛ все
        // последующие валидные записи. RawElement теперь потребляет любой узел
        TestSandbox.isolate(); TestSandbox.resetStore()
        let a = AppRule(name: "Первый", path: "/usr/bin/true", includeChildren: false, isCLI: true)
        let b = AppRule(name: "Второй", path: "/usr/bin/false", includeChildren: false, isCLI: true)
        let ja = String(data: try JSONEncoder().encode(a), encoding: .utf8) ?? "{}"
        let jb = String(data: try JSONEncoder().encode(b), encoding: .utf8) ?? "{}"
        let json = "{\"apps\":[\(ja),123,\"строка\",[\"a\"],\(jb)],\"servers\":[],\"lists\":[],\"globalChoice\":\"direct\"}"
        try json.write(to: Store.shared.stateURL, atomically: true, encoding: .utf8)
        Store.shared.reload()
        XCTAssertEqual(Store.shared.apps.map(\.name), ["Первый", "Второй"],
                       "три мусорных узла разных типов не должны обрывать массив")
    }

    func testFirstSnapshotTriggersExactlyOneFullSync() {
        let (vc, win) = makeVC(); _ = win
        var hits = 0
        vc.initialSyncAction = { hits += 1 }
        vc.daemonPresent = { true }
        vc.applyStatus(nil)                                    // нет снимка — нечего слать
        XCTAssertEqual(hits, 0)
        vc.applyStatus(DaemonState(generation: 1, bootID: "t-1"))
        XCTAssertEqual(hits, 1, "первый снимок — ровно один полный sync")
        vc.applyStatus(DaemonState(generation: 2, bootID: "t-1"))
        vc.applyStatus(DaemonState(generation: 3, bootID: "t-1", globalChoice: "srv-1"))
        XCTAssertEqual(hits, 1, "heartbeat/пуш не должны гонять sync каждый раз")
    }

    func testNoSyncWhenDaemonNotInstalled() {
        let (vc, win) = makeVC(); _ = win
        var hits = 0
        vc.initialSyncAction = { hits += 1 }
        vc.daemonPresent = { false }
        vc.applyStatus(DaemonState(generation: 1, bootID: "t-2"))
        XCTAssertEqual(hits, 0, "демона нет — sync слать некуда и незачем")
    }
}
