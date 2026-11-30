import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// Списки-сущности (шаг GUI/XPC): персист в state.json + развязка при
/// удалении сервера + толерантность к старому файлу. Хозяин применения —
/// демон (lists.json в /etc), но Store — источник JSON, который ему летит.
final class StoreListsTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    private let goodConf = """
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

    private var stateURL: URL {
        Paths.appSupport.appendingPathComponent("state.json")
    }

    private func clearLists() {
        for _ in 0..<Store.shared.lists.count { Store.shared.removeList(at: 0) }
    }

    func testAddListPersistsAndRoundTripsThroughKit() throws {
        clearLists()
        let rule = AddressRule(name: "Работа", domains: ["*.openai.com", "example.com"],
                               cidrs: ["203.0.113.0/24"], serverID: "srv-9")
        Store.shared.addList(rule)
        defer { clearLists() }
        XCTAssertEqual(Store.shared.lists, [rule])
        // то, что реально улетит демону, обязано обратно декодироваться Kit'ом
        let data = try Data(contentsOf: stateURL)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let raw = try XCTUnwrap(obj["lists"] as? [[String: Any]])
        let back = try JSONDecoder().decode([AddressRule].self,
                                            from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(back, [rule])
    }

    /// старый state.json без ключа lists — грузится, списков нет
    func testReloadToleratesFileWithoutListsKey() throws {
        let backup = (try? Data(contentsOf: stateURL)) ?? Data()
        defer { try? backup.write(to: stateURL); Store.shared.reload() }
        let legacy = #"{"apps":[],"servers":[]}"#
        try legacy.data(using: .utf8)!.write(to: stateURL)
        Store.shared.reload()
        XCTAssertTrue(Store.shared.lists.isEmpty)
    }

    /// битый lists-ключ (не массив объектов) — не роняет загрузку: списков нет,
    /// приложения/серверы живы (тот же принцип, что у AppRule-элементов)
    func testReloadSurvivesCorruptedListsKey() throws {
        let backup = (try? Data(contentsOf: stateURL)) ?? Data()
        defer { try? backup.write(to: stateURL); Store.shared.reload() }
        let broken = #"{"apps":[],"servers":[],"lists":"мусор"}"#
        try broken.data(using: .utf8)!.write(to: stateURL)
        Store.shared.reload()
        XCTAssertTrue(Store.shared.lists.isEmpty)
    }

    func testRemoveServerUnbindsLists() throws {
        let store = Store.shared
        clearLists()
        let src = FileManager.default.temporaryDirectory
            .appendingPathComponent("lists-\(UUID().uuidString).conf")
        try goodConf.write(to: src, atomically: true, encoding: .utf8)
        let spec = try store.importServer(from: src)
        defer { store.removeServer(id: spec.id); try? FileManager.default.removeItem(at: src) }
        store.addList(AddressRule(name: "L", domains: ["a.com"], serverID: spec.id))
        XCTAssertEqual(store.lists.first?.serverID, spec.id)
        store.removeServer(id: spec.id)
        // развязка = "" (авто), НЕ "direct": тишина предпочтительнее тихой
        // поездки через чужой путь (контракт «либо туннель, либо тишина»)
        XCTAssertEqual(store.lists.first?.serverID, "")
    }

    func testReplaceAndRemoveList() {
        let store = Store.shared
        clearLists()
        store.addList(AddressRule(name: "L1", domains: ["a.com"]))
        store.addList(AddressRule(name: "L2", domains: ["b.com"], serverID: "direct"))
        var upd = store.lists[0]
        upd.domains = ["a.com", "c.com"]
        upd.serverID = "direct"
        store.replaceList(at: 0, upd)
        XCTAssertEqual(store.lists[0].domains, ["a.com", "c.com"])
        XCTAssertEqual(store.lists[0].serverID, "direct")
        store.removeList(at: 1)
        XCTAssertEqual(store.lists.count, 1)
        store.removeList(at: 7)          // выход за границы — тихий no-op
        XCTAssertEqual(store.lists.count, 1)
        clearLists()
    }

    /// пустой список (ни доменов, ни CIDR) матчил бы ВЕСЬ трафик — Store его
    /// не заводит (правило не генерируется, но и строка-обманка не нужна)
    func testEmptyListRejected() {
        let store = Store.shared
        clearLists()
        store.addList(AddressRule(name: "пусто"))
        XCTAssertTrue(store.lists.isEmpty)
        clearLists()
    }
}
