import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-25/LR-26 (GUI): первый столбец «включена» в таблицах «Приложения» и
/// «Списки» + перетаскивание строк местами. Выключенная строка — полупрозрачная,
/// у приложения поля строки («Куда», «Дерево») остаются доступными: правило
/// настраивают ДО включения (в ядро выключенное правило не попадает). Drag-машина NSTableView тонкая, поэтому контракт проверяем
/// на трёх честных уровнях: колонка+чекбокс (viewFor), вид строки
/// (didAdd rowView + isEnabled контролов), и логика перестановки (pasteboard
/// провайдер + moveRow — тот же путь, по которому идёт acceptDrop).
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

    // MARK: выключенная строка — полупрозрачная, поля приложения доступны

    func testDisabledRowDimsButKeepsControlsEditable() throws {
        let t = try table(withColumn: "on")
        let onRow = NSTableRowView()
        let offRow = NSTableRowView()
        vc.tableView(t, didAdd: onRow, forRow: 0)
        vc.tableView(t, didAdd: offRow, forRow: 1)
        XCTAssertEqual(onRow.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertLessThan(offRow.alphaValue, 0.6, "выключенная строка — полупрозрачная")
        let popup = try XCTUnwrap(firstControl(NSPopUpButton.self, in: try cellFor("server", row: 1)))
        XCTAssertTrue(popup.isEnabled, "выключенное правило настраивают ДО включения")
        let tree = try XCTUnwrap(firstControl(NSButton.self, in: try cellFor("tree", row: 1)))
        XCTAssertTrue(tree.isEnabled, "«Дерево» у выключенной строки тоже доступно")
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

    func testDropIndexInsertionSemantics() {
        // feedback .regular: proposed row — точка вставки (.above);
        // итог после удаления источника = row-1 при вставке ниже источника
        XCTAssertEqual(MainViewController.dropIndex(0, from: 0, rowCount: 2), 0,
                       "щель над собой — без перестановки")
        XCTAssertEqual(MainViewController.dropIndex(1, from: 0, rowCount: 2), 0,
                       "щель сразу под источником — без перестановки")
        XCTAssertEqual(MainViewController.dropIndex(2, from: 0, rowCount: 2), 1,
                       "щель под последней строкой — в конец")
        XCTAssertEqual(MainViewController.dropIndex(0, from: 1, rowCount: 2), 0,
                       "щель над соседом сверху — источник встаёт туда")
        XCTAssertEqual(MainViewController.dropIndex(-1, from: 0, rowCount: 2), 1,
                       "мимо строк — прижать к концу")
        XCTAssertEqual(MainViewController.dropIndex(5, from: 0, rowCount: 2), 1,
                       "за краем — прижать к концу")
        XCTAssertEqual(MainViewController.dropIndex(3, from: 2, rowCount: 3), 2,
                       "щель под собой в конце — без перестановки")
        XCTAssertEqual(MainViewController.dropIndex(0, from: 2, rowCount: 3), 0,
                       "в начало сверху вниз — без поправки")
    }

    // MARK: acceptDrop — метод NSTableViewDataSource, который AppKit зовёт
    // на отпускании (прогон №10: prepare/performDragOperation, которые у нас
    // стояли, объявлены только в NSDragging.h для вьюшки-получателя; AppKit
    // никогда не вызывает их на dataSource/delegate, и дроп молча
    // откатывался, пока acceptDrop не был реализован)

    private final class FakeDragInfo: NSObject, NSDraggingInfo {
        private let pb: NSPasteboard
        private let mask: NSDragOperation
        init(pasteboard: NSPasteboard, mask: NSDragOperation) {
            self.pb = pasteboard
            self.mask = mask
        }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { mask }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { NSImage(size: .zero) }
        var draggingPasteboard: NSPasteboard { pb }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 0 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func namesOfPromisedFilesDroppedAtDestination(
            at dropDestination: URL) -> [String]? { nil }
        var draggingFormation: NSDraggingFormation = .none
        var animatesToDestination: Bool = false
        var numberOfValidItemsForDrop: Int = 1
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions,
                                    for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: (NSDraggingItem, Int,
                                                  UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    private func dragInfo(table: NSTableView, kind: String, index: Int) -> FakeDragInfo {
        let pb = NSPasteboard(name: .init("test.drag.\(kind).\(index)"))
        pb.clearContents()
        let w = vc.tableView(table, pasteboardWriterForRow: index)
        precondition(w != nil, "нет pasteboardWriter для \(kind):\(index)")
        precondition(pb.setData(Data("\(kind):\(index)".utf8),
                                forType: MainViewController.rowDragType),
                     "setData в частный pasteboard не прошёл")
        return FakeDragInfo(pasteboard: pb, mask: .move)
    }

    /// сегмент-контроль вкладок — как в TabsOrderTests: рекурсией по иерархии
    /// вьюх (сам `segment` в контроллере private)
    private var segment: NSSegmentedControl {
        findSegment(vc.view)!
    }

    private func findSegment(_ v: NSView) -> NSSegmentedControl? {
        if let s = v as? NSSegmentedControl { return s }
        for sub in v.subviews {
            if let s = findSegment(sub) { return s }
        }
        return nil
    }

    private func fileDragInfo(_ path: String) -> FakeDragInfo {
        let pb = NSPasteboard(name: .init("test.filedrag.\(path.hash)"))
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([NSURL(fileURLWithPath: path)]))
        return FakeDragInfo(pasteboard: pb, mask: .copy)
    }

    func testAcceptDropMovesAppRowDown() throws {
        // «on»(0) ↔ «off»(1): щель под последней строкой (row=2) → в конец
        let apps = try table(withColumn: "on")
        let info = dragInfo(table: apps, kind: "app", index: 0)
        XCTAssertTrue(vc.tableView(apps, acceptDrop: info, row: 2, dropOperation: .above),
                      "drop обязан быть зачтён (acceptDrop → move)")
        XCTAssertEqual(Store.shared.apps.map(\.name), ["off", "on"])
    }

    func testAcceptDropMovesAppRowUp() throws {
        let apps = try table(withColumn: "on")
        let info = dragInfo(table: apps, kind: "app", index: 1)
        XCTAssertTrue(vc.tableView(apps, acceptDrop: info, row: 0, dropOperation: .above))
        XCTAssertEqual(Store.shared.apps.map(\.name), ["off", "on"])
    }

    func testAcceptDropGapRightBelowSourceIsNoop() throws {
        // щель сразу под источником: row-1 == from — порядок не меняется
        let apps = try table(withColumn: "on")
        let info = dragInfo(table: apps, kind: "app", index: 0)
        XCTAssertTrue(vc.tableView(apps, acceptDrop: info, row: 1, dropOperation: .above))
        XCTAssertEqual(Store.shared.apps.map(\.name), ["on", "off"])
    }

    func testAcceptDropMovesListRow() throws {
        let lists = try table(withColumn: "lon")
        let info = dragInfo(table: lists, kind: "list", index: 0)
        XCTAssertTrue(vc.tableView(lists, acceptDrop: info, row: 2, dropOperation: .above))
        XCTAssertEqual(Store.shared.lists.map(\.name), ["loff", "lon"])
    }

    func testAcceptDropRejectsForeignTable() throws {
        // drag из «Списков» в «Приложения» (payload «list», таблица apps) —
        // отказ, порядок не меняется
        let apps = try table(withColumn: "on")
        let lists = try table(withColumn: "lon")
        let wrong = dragInfo(table: lists, kind: "list", index: 0)
        XCTAssertFalse(vc.tableView(apps, acceptDrop: wrong, row: 0, dropOperation: .above),
                       "cross-table drop запрещён")
        XCTAssertEqual(Store.shared.apps.map(\.name), ["on", "off"],
                       "порядок должен остаться")
    }

    func testAcceptDropSameRowIsNoop() throws {
        let apps = try table(withColumn: "on")
        let info = dragInfo(table: apps, kind: "app", index: 0)
        XCTAssertTrue(vc.tableView(apps, acceptDrop: info, row: 0, dropOperation: .above))
        XCTAssertEqual(Store.shared.apps.map(\.name), ["on", "off"],
                       "бросок в щель над собой — без перестановки")
    }

    func testAcceptDropRejectsStalePayload() throws {
        // payload из прошлого состояния таблицы (reloadData во время drag):
        // индекс вне строк — отказ, а не молчаливый no-op с «успехом»
        let apps = try table(withColumn: "on")
        let pb = NSPasteboard(name: .init("test.stale"))
        pb.clearContents()
        XCTAssertTrue(pb.setData(Data("app:7".utf8), forType: MainViewController.rowDragType))
        XCTAssertFalse(vc.tableView(apps, acceptDrop: FakeDragInfo(pasteboard: pb, mask: .move),
                                    row: 0, dropOperation: .above))
        XCTAssertEqual(Store.shared.apps.map(\.name), ["on", "off"])
    }

    // MARK: validateDrop — ховер-врата (прогон №10 оставил их без тестов)

    func testValidateDropAllowsOwnTableAndRejectsForeign() throws {
        let apps = try table(withColumn: "on")
        let lists = try table(withColumn: "lon")
        let mine = dragInfo(table: apps, kind: "app", index: 0)
        XCTAssertEqual(vc.tableView(apps, validateDrop: mine, proposedRow: 1,
                                    proposedDropOperation: .above), .move)
        let foreign = dragInfo(table: lists, kind: "list", index: 0)
        XCTAssertEqual(vc.tableView(apps, validateDrop: foreign, proposedRow: 1,
                                    proposedDropOperation: .above), [],
                       "cross-table ховер запрещён")
    }

    func testValidateDropFileURLOnlyAppsTabZero() throws {
        let apps = try table(withColumn: "on")
        let lists = try table(withColumn: "lon")
        let tmp = NSTemporaryDirectory() + "probe-app-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: tmp, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let files = fileDragInfo(tmp)
        segment.selectedSegment = 0
        XCTAssertEqual(vc.tableView(apps, validateDrop: files, proposedRow: 0,
                                    proposedDropOperation: .on), .copy,
                       "файлы принимаем только в «Приложениях» на вкладке 0")
        XCTAssertEqual(vc.tableView(lists, validateDrop: files, proposedRow: 0,
                                    proposedDropOperation: .on), [],
                       "в «Списках» файловый drop запрещён")
        segment.selectedSegment = 1
        XCTAssertEqual(vc.tableView(apps, validateDrop: files, proposedRow: 0,
                                    proposedDropOperation: .on), [],
                       "на вкладке 1 файловый drop запрещён")
        segment.selectedSegment = 0
    }

    func testAcceptDropFileURLAddsAppOnTabZero() throws {
        let apps = try table(withColumn: "on")
        let before = Store.shared.apps.count
        // addAppURL берёт .app-бандлы И исполняемые файлы (CLI): временный
        // файл делаем исполняемым, чтобы CLI-ветка сработала в тесте
        let tmp = NSTemporaryDirectory() + "probe-app-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: tmp, contents: Data("x".utf8))
        try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                               ofItemAtPath: tmp)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        segment.selectedSegment = 0
        XCTAssertTrue(vc.tableView(apps, acceptDrop: fileDragInfo(tmp),
                                   row: 0, dropOperation: .on))
        XCTAssertEqual(Store.shared.apps.count, before + 1,
                       "файл из Finder добавляет приложение")
    }

    func testAcceptDropFileURLRejectedOnListsTable() throws {
        let lists = try table(withColumn: "lon")
        let before = Store.shared.apps.count
        let tmp = NSTemporaryDirectory() + "probe-app-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: tmp, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        segment.selectedSegment = 0
        XCTAssertFalse(vc.tableView(lists, acceptDrop: fileDragInfo(tmp),
                                    row: 0, dropOperation: .on),
                       "G-4: файловый drop в чужую таблицу не проходит даже мимо validateDrop")
        XCTAssertEqual(Store.shared.apps.count, before)
    }
}
