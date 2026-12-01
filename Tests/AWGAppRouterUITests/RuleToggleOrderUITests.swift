import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-25/LR-26 (GUI): первый столбец «включена» в таблицах «Приложения» и
/// «Списки» + перетаскивание строк местами. Выключенная строка — полупрозрачная,
/// все кликабельные поля строки (попап сервера, «Хелперы», «Дерево», «Куда»)
/// неактивны, пока строку не включат: disabled-правило не должно выглядеть
/// редактируемым. Drag-машина NSTableView тонкая, поэтому контракт проверяем
/// на трёх честных уровнях: колонка+чекбокс (viewFor), дизейбл строки
/// (didAdd rowView + isEnabled контролов), и логика перестановки (pasteboard
/// провайдер + moveRow — тот же путь, по которому идёт performDragOperation).
final class RuleToggleOrderUITests: XCTestCase {
    override class func setUp() {
        TestSandbox.isolate()
        TestSandbox.resetStore()
    }

    private var vc: MainViewController!
    private var win: NSWindow!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        let store = Store.shared
        for _ in 0..<store.apps.count { store.removeApp(at: 0) }
        for _ in 0..<store.lists.count { store.removeList(at: 0) }
        store.addApp(AppRule(name: "on", path: "/bin/on", isCLI: true))
        store.addApp(AppRule(name: "off", path: "/bin/off", isCLI: true))
        store.setAppEnabled(false, at: 1)
        store.addList(AddressRule(name: "lon", domains: ["a.example"]))
        store.addList(AddressRule(name: "loff", domains: ["b.example"]))
        store.setListEnabled(false, at: 1)
        vc = MainViewController()
        win = NSWindow(contentViewController: vc)
        win.setContentSize(NSSize(width: 640, height: 520))
    }

    override func tearDown() {
        for _ in 0..<Store.shared.apps.count { Store.shared.removeApp(at: 0) }
        for _ in 0..<Store.shared.lists.count { Store.shared.removeList(at: 0) }
        vc = nil
        win = nil
        super.tearDown()
    }

    // MARK: поиск таблиц/контролов

    private func table(withColumn id: String) throws -> NSTableView {
        func walk(_ v: NSView) -> NSTableView? {
            if let t = v as? NSTableView,
               t.tableColumns.contains(where: { $0.identifier.rawValue == id }) { return t }
            for s in v.subviews { if let f = walk(s) { return f } }
            return nil
        }
        return try XCTUnwrap(win.contentView.flatMap(walk), "таблица с колонкой \(id)")
    }

    private func cellFor(_ colID: String, row: Int) throws -> NSView {
        let t = try table(withColumn: colID)
        let col = try XCTUnwrap(t.tableColumns.first { $0.identifier.rawValue == colID })
        return try XCTUnwrap(vc.tableView(t, viewFor: col, row: row))
    }

    private func firstControl<V: NSView>(_ type: V.Type, in v: NSView) -> V? {
        if let b = v as? V, (b is NSButton ? (b as! NSButton).action != nil : true) { return b }
        for s in v.subviews { if let f = firstControl(type, in: s) { return f } }
        return nil
    }

    // MARK: колонка «включена»

    func testAppsFirstColumnIsEnabledCheckbox() throws {
        let t = try table(withColumn: "on")
        XCTAssertEqual(t.tableColumns.first?.identifier.rawValue, "on",
                       "чекбокс «включена» обязан быть ПЕРВЫМ столбцом")
        let onCB = try XCTUnwrap(firstControl(NSButton.self, in: try cellFor("on", row: 0)))
        let offCB = try XCTUnwrap(firstControl(NSButton.self, in: try cellFor("on", row: 1)))
        XCTAssertEqual(onCB.state, .on)
        XCTAssertEqual(offCB.state, .off)
        offCB.performClick(nil)
        XCTAssertTrue(Store.shared.apps[1].enabled, "клик тумбла включает правило")
    }

    func testListsFirstColumnIsEnabledCheckbox() throws {
        let t = try table(withColumn: "lon")
        XCTAssertEqual(t.tableColumns.first?.identifier.rawValue, "lon")
        let cb = try XCTUnwrap(firstControl(NSButton.self, in: try cellFor("lon", row: 1)))
        XCTAssertEqual(cb.state, .off)
        cb.performClick(nil)
        XCTAssertTrue(Store.shared.lists[1].enabled)
    }

    // MARK: выключенная строка — disabled целиком

    func testDisabledRowDimsAndDisablesControls() throws {
        let t = try table(withColumn: "on")
        let onRow = NSTableRowView()
        let offRow = NSTableRowView()
        vc.tableView(t, didAdd: onRow, forRow: 0)
        vc.tableView(t, didAdd: offRow, forRow: 1)
        XCTAssertEqual(onRow.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertLessThan(offRow.alphaValue, 0.6, "выключенная строка — полупрозрачная")
        let popup = try XCTUnwrap(firstControl(NSPopUpButton.self, in: try cellFor("server", row: 1)))
        XCTAssertFalse(popup.isEnabled, "выключенное правило недоступно для правок")
        let tree = try XCTUnwrap(firstControl(NSButton.self, in: try cellFor("tree", row: 1)))
        XCTAssertFalse(tree.isEnabled)
        let livePopup = try XCTUnwrap(firstControl(NSPopUpButton.self, in: try cellFor("server", row: 0)))
        XCTAssertTrue(livePopup.isEnabled)
    }

    func testDisabledListRowDisablesRoutePopup() throws {
        let popup = try XCTUnwrap(firstControl(NSPopUpButton.self, in: try cellFor("lroute", row: 1)))
        XCTAssertFalse(popup.isEnabled, "у выключенного списка «Куда» некликабельна")
        let live = try XCTUnwrap(firstControl(NSPopUpButton.self, in: try cellFor("lroute", row: 0)))
        XCTAssertTrue(live.isEnabled)
    }

    // MARK: перетаскивание

    func testRowsProvidePasteboardForReordering() throws {
        let apps = try table(withColumn: "on")
        let lists = try table(withColumn: "lon")
        XCTAssertNotNil(vc.tableView(apps, pasteboardWriterForRow: 0),
                        "строки «Приложений» обязаны отдаваться drag-машине")
        XCTAssertNotNil(vc.tableView(lists, pasteboardWriterForRow: 0),
                        "строки «Списков» — тоже")
        // живой repro 01.12: локальный drag NSTableView по умолчанию докладывает
        // не .move — валидация есть, но perform не вызывается вовсе; источник
        // обязан разрешать перестановку (маска — статический хелп, чтобы
        // живой NSDraggingSession в тесте не требовался)
        XCTAssertTrue(MainViewController.sourceMask(for: .withinApplication).contains(.move),
                      "источник обязан разрешать .move для внутренних перестановок")
    }

    func testMoveRowReordersTableAndStore() throws {
        vc.moveAppRow(from: 0, to: 1)
        XCTAssertEqual(Store.shared.apps.map(\.name), ["off", "on"])
        let t = try table(withColumn: "on")
        XCTAssertEqual(vc.numberOfRows(in: t), 2)
        vc.moveListRow(from: 0, to: 1)
        XCTAssertEqual(Store.shared.lists.map(\.name), ["loff", "lon"])
    }

    func testRowDragPayloadRoundTripsThroughPasteboard() throws {
        // writer → pasteboard → payload: тот же путь, что внутри drag-операции;
        // payload различает таблицы, чтобы drag из «Списков» не долетал до «Приложений»
        let apps = try table(withColumn: "on")
        let lists = try table(withColumn: "lon")
        let pb = NSPasteboard(name: .init("test.rowdrag"))
        guard let w = vc.tableView(apps, pasteboardWriterForRow: 1) else {
            return XCTFail("нет writer у строки приложений")
        }
        pb.writeObjects([w])
        let p1 = try XCTUnwrap(MainViewController.rowDragPayload(pb))
        XCTAssertEqual(p1.kind, "app")
        XCTAssertEqual(p1.index, 1)
        let pb2 = NSPasteboard(name: .init("test.rowdrag2"))
        if let w2 = vc.tableView(lists, pasteboardWriterForRow: 0) {
            pb2.writeObjects([w2])
        }
        let p2 = try XCTUnwrap(MainViewController.rowDragPayload(pb2))
        XCTAssertEqual(p2.kind, "list")
        XCTAssertEqual(p2.index, 0)
        let pb3 = NSPasteboard(name: .init("test.rowdrag3"))
        pb3.writeObjects(["не наше" as NSString])
        XCTAssertNil(MainViewController.rowDragPayload(pb3))
    }

    func testAdjustedDropIndexFollowsTableToolSemantics() {
        // destination — строка под курсором; итоговый индекс после удаления
        // источника — на единицу меньше, если вставка ниже источника
        // (классика TableTool)
        XCTAssertEqual(MainViewController.adjustedDropIndex(from: 0, destination: 0, rowCount: 2), 0)
        XCTAssertEqual(MainViewController.adjustedDropIndex(from: 0, destination: 1, rowCount: 2), 0,
                       "бросок «прямо под себя» — без перестановки")
        XCTAssertEqual(MainViewController.adjustedDropIndex(from: 0, destination: 2, rowCount: 2), 1,
                       "в конец — последний индекс")
        XCTAssertEqual(MainViewController.adjustedDropIndex(from: 1, destination: 0, rowCount: 2), 0)
        XCTAssertEqual(MainViewController.adjustedDropIndex(from: 0, destination: -1, rowCount: 2), 1,
                       "мимо строк — прижать к концу")
    }
}
