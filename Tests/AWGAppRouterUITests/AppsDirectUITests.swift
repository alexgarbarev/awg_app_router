import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-5 (ветка C, GUI-половина): попап «Сервер» в таблице приложений обязан
/// совпасть с попапом «Куда» из редактора списков (единый ListsUI.popupItems:
/// «Авто (первый включённый)» / «Напрямую» / серверы, сирота с ⚠), а колонка
/// «Трафик» — перестать пугать ⚠ у приложения, которое НАПРЯМУЮ по выбору.
final class AppsDirectUITests: XCTestCase {
    override class func setUp() {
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

    private var vc: MainViewController!
    private var win: NSWindow!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        let store = Store.shared
        for a in store.apps { store.removeApp(at: 0) }
        for s in store.servers { store.removeServer(id: s.id) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("appdirect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in ["Амстердам", "Рига"] {
            let url = dir.appendingPathComponent("\(n).conf")
            try conf.replacingOccurrences(of: "192.0.2.10",
                                          with: n == "Рига" ? "192.0.2.11" : "192.0.2.10")
                .write(to: url, atomically: true, encoding: .utf8)
            _ = try store.importServer(from: url)
        }
        store.setServerEnabled(store.servers[0].id, true)   // Амстердам включён, Рига — нет
        store.addApp(AppRule(name: "curl", path: "/usr/bin/curl",
                             includeChildren: false, isCLI: true))
        vc = MainViewController()
        win = NSWindow(contentViewController: vc)
        win.setContentSize(NSSize(width: 640, height: 520))
    }

    override func tearDown() {
        for _ in 0..<Store.shared.apps.count { Store.shared.removeApp(at: 0) }
        for s in Store.shared.servers { Store.shared.removeServer(id: s.id) }
        vc = nil
        win = nil
        super.tearDown()
    }

    private func appsTable() throws -> NSTableView {
        func walk(_ v: NSView) -> NSTableView? {
            if let t = v as? NSTableView,
               t.tableColumns.contains(where: { $0.identifier.rawValue == "server" }) { return t }
            for s in v.subviews { if let f = walk(s) { return f } }
            return nil
        }
        return try XCTUnwrap(win.contentView.flatMap(walk), "таблица приложений (колонка server)")
    }

    private func popupIn(_ v: NSView) -> NSPopUpButton? {
        if let p = v as? NSPopUpButton { return p }
        for s in v.subviews { if let f = popupIn(s) { return f } }
        return nil
    }

    /// тот же состав и тот же порядок, что у редактора списков
    func testAppsPopupMatchesListsPopup() throws {
        let t = try appsTable()
        let col = try XCTUnwrap(t.tableColumns.first { $0.identifier.rawValue == "server" })
        let cellView = try XCTUnwrap(vc.tableView(t, viewFor: col, row: 0))
        let popup = try XCTUnwrap(popupIn(cellView), "в колонке «Сервер» ожидался NSPopUpButton")
        let want = ListsUI.popupItems(servers: Store.shared.servers)
        XCTAssertEqual(popup.itemTitles, want.map(\.title),
            "попап приложений = попап списков (Авто/Напрямую/серверы)")
        XCTAssertEqual(popup.indexOfSelectedItem,
                       ListsUI.popupSelectionIndex(id: "", items: want),
                       "пустой serverID обязан выделять «Авто», а не первый сервер молча")
    }

    /// сирота (сервер удалён) не должна молча превращаться в «Авто»
    func testAppsPopupShowsOrphanServer() throws {
        Store.shared.setAppServer("srv-gone", at: 0)
        let t = try appsTable()
        let col = try XCTUnwrap(t.tableColumns.first { $0.identifier.rawValue == "server" })
        let cellView = try XCTUnwrap(vc.tableView(t, viewFor: col, row: 0))
        let popup = try XCTUnwrap(popupIn(cellView))
        XCTAssertTrue(popup.itemTitles.contains { $0.contains("srv-gone") && $0.contains("⚠") },
                      "удалённый сервер обязан быть видно в попапе, got \(popup.itemTitles)")
        XCTAssertEqual(popup.indexOfSelectedItem,
                       ListsUI.popupSelectionIndex(id: "srv-gone",
                           items: ListsUI.popupItems(servers: Store.shared.servers,
                                                     orphan: "srv-gone")))
    }

    /// «Напрямую» выбирается прямо в строке и пишется сразу (как в «Приложениях»
    /// chose сервер), без редактора
    func testAppsPopupDirectWritesAndApplies() throws {
        let t = try appsTable()
        let col = try XCTUnwrap(t.tableColumns.first { $0.identifier.rawValue == "server" })
        let cellView = try XCTUnwrap(vc.tableView(t, viewFor: col, row: 0))
        let popup = try XCTUnwrap(popupIn(cellView))
        let di = popup.indexOfItem(withTitle: "Напрямую")
        XCTAssertNotEqual(di, -1, "нет пункта «Напрямую»")
        popup.selectItem(at: di)
        popup.target?.perform(popup.action, with: popup)
        XCTAssertEqual(Store.shared.apps.first?.serverID, ListsUI.directID)
        popup.selectItem(at: popup.indexOfItem(withTitle: "Авто (первый включённый)"))
        popup.target?.perform(popup.action, with: popup)
        XCTAssertEqual(Store.shared.apps.first?.serverID, ListsUI.autoID,
            "«Авто» обязано писать пустой serverID (первый включённый)")
    }

    /// direct-приложение: его прямые сокеты — выбор пользователя, а не «залипшая
    /// дыра»; ⚠ при desired == direct быть не должно
    func testConnsColumnNoWarningForChosenDirect() throws {
        let t = try appsTable()
        let col = try XCTUnwrap(t.tableColumns.first { $0.identifier.rawValue == "conns" })
        vc.applyStatus(DaemonState(boxRunning: true, tunUp: true,
            appRoutes: [AppRouteState(name: "curl", selector: "app-0", desired: "direct",
                                      actual: "direct", carrying: true,
                                      directConns: 3, tunConns: 0)]))
        let cellView = try XCTUnwrap(vc.tableView(t, viewFor: col, row: 0))
        func tfIn(_ v: NSView) -> NSTextField? {
            if let f = v as? NSTextField { return f }
            for s in v.subviews { if let f = tfIn(s) { return f } }
            return nil
        }
        let tf = try XCTUnwrap(tfIn(cellView))
        XCTAssertTrue(tf.stringValue.contains("напрямую"),
                      "direct-приложение должно честно показывать прямые сокеты, got «\(tf.stringValue)»")
        XCTAssertFalse(tf.stringValue.contains("⚠"),
            "выбранный direct — не авария: \(tf.stringValue)")
    }
}
