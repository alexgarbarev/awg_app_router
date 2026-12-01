import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-25 (чекбокс «включена») + LR-26 (перетаскивание строк) — Store-слой:
/// персист тумбла в state.json и перестановка порядка строк. Порядок — это
/// приоритет (правила печатаются по порядку таблицы), значит move — полноценная
/// мутация состояния, обязан переживать reload так же, как add/remove.
final class StoreEnableMoveTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private var stateURL: URL {
        Paths.appSupport.appendingPathComponent("state.json")
    }

    private func clearAll() {
        for _ in 0..<Store.shared.apps.count { Store.shared.removeApp(at: 0) }
        for _ in 0..<Store.shared.lists.count { Store.shared.removeList(at: 0) }
    }

    // MARK: приложения

    func testSetAppEnabledPersists() throws {
        clearAll()
        defer { clearAll() }
        Store.shared.addApp(AppRule(name: "a", path: "/bin/a", isCLI: true))
        Store.shared.addApp(AppRule(name: "b", path: "/bin/b", isCLI: true))
        Store.shared.setAppEnabled(false, at: 1)
        XCTAssertFalse(Store.shared.apps[1].enabled)
        XCTAssertTrue(Store.shared.apps[0].enabled)
        // на диске — тот же тумбл (демон читает этот JSON через GUI→XPC)
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: stateURL))
            as? [String: Any]
        let diskApps = (root?["apps"] as? [[String: Any]]) ?? []
        XCTAssertEqual(diskApps.count, 2)
        XCTAssertEqual(diskApps[1]["enabled"] as? Bool, false)
        Store.shared.reload()
        XCTAssertFalse(Store.shared.apps[1].enabled, "тумбл переживает перезагрузку")
        Store.shared.setAppEnabled(true, at: 1)
    }

    func testMoveAppReordersAndPersists() throws {
        clearAll()
        defer { clearAll() }
        for n in ["a", "b", "c"] {
            Store.shared.addApp(AppRule(name: n, path: "/bin/" + n, isCLI: true))
        }
        Store.shared.moveApp(from: 0, to: 2)      // [b, c, a]
        XCTAssertEqual(Store.shared.apps.map(\.name), ["b", "c", "a"])
        Store.shared.moveApp(from: 2, to: 0)      // [a, b, c]
        XCTAssertEqual(Store.shared.apps.map(\.name), ["a", "b", "c"])
        Store.shared.moveApp(from: 1, to: 1)      // self — без паники
        XCTAssertEqual(Store.shared.apps.map(\.name), ["a", "b", "c"])
        Store.shared.moveApp(from: 0, to: 99)     // за краем — прижимаем
        XCTAssertEqual(Store.shared.apps.map(\.name), ["b", "c", "a"])
        Store.shared.moveApp(from: 2, to: 0)      // снова [a, b, c]
        Store.shared.reload()
        XCTAssertEqual(Store.shared.apps.map(\.name), ["a", "b", "c"],
                       "порядок = приоритет, перестановка обязана персиститься")
    }

    // MARK: списки

    func testSetListEnabledPersists() throws {
        clearAll()
        defer { clearAll() }
        Store.shared.addList(AddressRule(name: "l1", domains: ["x.example"]))
        Store.shared.setListEnabled(false, at: 0)
        XCTAssertFalse(Store.shared.lists[0].enabled)
        let disk = try JSONDecoder().decode([AddressRule].self,
              from: Data(Store.shared.listsJSONText.utf8))
        XCTAssertFalse(disk[0].enabled, "в listsJSON для демона поле уехало")
        Store.shared.reload()
        XCTAssertFalse(Store.shared.lists[0].enabled)
        Store.shared.setListEnabled(true, at: 0)
    }

    func testMoveListReordersAndPersists() throws {
        clearAll()
        defer { clearAll() }
        Store.shared.addList(AddressRule(name: "l1", domains: ["a.example"]))
        Store.shared.addList(AddressRule(name: "l2", domains: ["b.example"]))
        Store.shared.addList(AddressRule(name: "l3", domains: ["c.example"]))
        Store.shared.moveList(from: 2, to: 0)
        XCTAssertEqual(Store.shared.lists.map(\.name), ["l3", "l1", "l2"])
        Store.shared.reload()
        XCTAssertEqual(Store.shared.lists.map(\.name), ["l3", "l1", "l2"])
        Store.shared.moveList(from: 0, to: 2)
    }
}
