import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-18/LR-19 (живой UI/UX-ревью к 1.1.10): на вкладке «Списки» нет кнопки ⟳
/// (единственный бар в окне без ручного refresh), а колонка «Куда» — readonly
/// метка: сменить маршрут можно только через «Изменить…» (в «Приложениях»
/// давно dropdown прямо в строке).
final class ListsControlsTests: XCTestCase {
    override class func setUp() {
        TestSandbox.isolate()
        TestSandbox.resetStore()
    }

    private var vc: MainViewController!
    private var win: NSWindow!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        for _ in 0..<Store.shared.lists.count { Store.shared.removeList(at: 0) }
        Store.shared.addList(AddressRule(name: "Работа", domains: ["example.com"],
                                         serverID: "direct"))
        vc = MainViewController()
        win = NSWindow(contentViewController: vc)
        win.setContentSize(NSSize(width: 640, height: 520))
    }

    override func tearDown() {
        for _ in 0..<Store.shared.lists.count { Store.shared.removeList(at: 0) }
        vc = nil
        win = nil
        super.tearDown()
    }

    private func listsTable() throws -> NSTableView {
        func walk(_ v: NSView) -> NSTableView? {
            if let t = v as? NSTableView,
               t.tableColumns.contains(where: { $0.identifier.rawValue == "lroute" }) { return t }
            for s in v.subviews { if let f = walk(s) { return f } }
            return nil
        }
        return try XCTUnwrap(win.contentView.flatMap(walk), "таблица списков (колонка lroute) не найдена")
    }

    /// LR-18: бар вкладке «Списки» обязан иметь ⟳ — живой демон мог уйти/
    /// сменить состояние, а событийный refresh приходит только со своим
    /// sync; кнопка «Обновить» есть на серверах и приложениях, здесь её нет.
    func testListsBarHasRefreshButton() throws {
        let b = try XCTUnwrap(win.contentView?.descendantMarked("refresh-lists") as? NSButton,
            "на вкладке «Списки» нет кнопки refresh (id=refresh-lists)")
        XCTAssertNotNil(b.action, "refresh-lists без действия")
        XCTAssertNotNil(b.target, "refresh-lists без цели")
    }

    /// LR-19: «Куда» — dropdown с теми же пунктами, что попап маршрута в
    /// редакторе (Авто/Напрямую/серверы), выделение = serverID строки;
    /// честная факт-строка снимается с тултипа, цель/действие — живые.
    func testRouteColumnIsDropdownWithRouteItems() throws {
        let t = try listsTable()
        let col = try XCTUnwrap(t.tableColumns.first { $0.identifier.rawValue == "lroute" })
        let cellView = try XCTUnwrap(vc.tableView(t, viewFor: col, row: 0))
        func popupIn(_ v: NSView) -> NSPopUpButton? {
            if let p = v as? NSPopUpButton { return p }
            for s in v.subviews { if let f = popupIn(s) { return f } }
            return nil
        }
        let popup = try XCTUnwrap(popupIn(cellView), "в колонке «Куда» ожидается NSPopUpButton, got \(type(of: cellView))")
        XCTAssertNotNil(popup.action, "dropdown маршрута без действия")
        XCTAssertNotNil(popup.target, "dropdown маршрута без цели")
        let want = ListsUI.popupItems(servers: Store.shared.servers, orphan: "direct")
        XCTAssertEqual(popup.itemTitles, want.map(\.title), "пункты dropdown должны совпадать с попапом редактора")
        XCTAssertEqual(popup.indexOfSelectedItem, ListsUI.popupSelectionIndex(id: "direct", items: want),
            "выделение обязано отражать serverID строки (direct)")
        XCTAssertFalse((popup.toolTip ?? "").isEmpty, "из dropdown не должна теряться честная строка маршрута (тултип)")
    }

    /// выбор в dropdown обязан применяться сразу (как в «Приложениях»), без
    /// «Изменить…»
    func testDropdownSelectionRewritesListRoute() throws {
        let t = try listsTable()
        let col = try XCTUnwrap(t.tableColumns.first { $0.identifier.rawValue == "lroute" })
        let cellView = try XCTUnwrap(vc.tableView(t, viewFor: col, row: 0))
        win.contentView?.addSubview(cellView)
        func popupIn(_ v: NSView) -> NSPopUpButton? {
            if let p = v as? NSPopUpButton { return p }
            for s in v.subviews { if let f = popupIn(s) { return f } }
            return nil
        }
        let popup = try XCTUnwrap(popupIn(cellView))
        let autoIdx = popup.indexOfItem(withTitle: "Авто (первый включённый)")
        XCTAssertNotEqual(autoIdx, -1, "нет пункта «Авто» в dropdown маршрута")
        popup.selectItem(at: autoIdx)
        popup.target?.perform(popup.action, with: popup)
        XCTAssertEqual(Store.shared.lists.first?.serverID, ListsUI.autoID,
            "выбор «Авто» в dropdown обязан записать autoID в список")
    }
}
