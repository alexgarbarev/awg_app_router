import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-6 (ветка D, GUI-половина): чекбокс «Дерево» доступен и для CLI-строк —
/// ядро матчит цепочку по per-element regex (basename), патч не нужен
/// (контракт ядра — в ProcessTreeTests). Для новых CLI-строк тумбл выключен
/// (побайтовая совместимость конфигов), колонка «потомки» у CLI остаётся «—».
final class TreeColumnUITests: XCTestCase {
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
        store.addApp(AppRule(name: "curl", path: "/usr/bin/curl",
                             includeChildren: false, isCLI: true))
        vc = MainViewController()
        win = NSWindow(contentViewController: vc)
        win.setContentSize(NSSize(width: 640, height: 520))
    }

    override func tearDown() {
        for _ in 0..<Store.shared.apps.count { Store.shared.removeApp(at: 0) }
        vc = nil
        win = nil
        super.tearDown()
    }

    private func treeCell(_ row: Int) throws -> NSView {
        func walk(_ v: NSView) -> NSTableView? {
            if let t = v as? NSTableView,
               t.tableColumns.contains(where: { $0.identifier.rawValue == "tree" }) { return t }
            for s in v.subviews { if let f = walk(s) { return f } }
            return nil
        }
        let t = try XCTUnwrap(win.contentView.flatMap(walk), "таблица с колонкой tree")
        let col = try XCTUnwrap(t.tableColumns.first { $0.identifier.rawValue == "tree" })
        return try XCTUnwrap(vc.tableView(t, viewFor: col, row: row))
    }

    private func checkbox(_ v: NSView) -> NSButton? {
        // в cellView колонки «Дерево» других кнопок нет — берём первую
        if let b = v as? NSButton, b.action != nil { return b }
        for s in v.subviews { if let f = checkbox(s) { return f } }
        return nil
    }

    func testCLIRowHasTreeCheckbox() throws {
        let cellView = try treeCell(0)
        let cb = try XCTUnwrap(checkbox(cellView),
            "CLI-строка обязана получить чекбокс «Дерево» (раньше была прочерк-заглушка)")
        XCTAssertEqual(cb.state, .off, "новые CLI-строки — дерево выключено (конфиг побайтово как раньше)")
        // клик пишет store
        cb.state = .on
        cb.target?.perform(cb.action, with: cb)
        XCTAssertTrue(Store.shared.apps[0].processTree, "тумбл не долетел до Store")
    }

    func testKidsColumnStillDashForCLI() throws {
        func walk(_ v: NSView) -> NSTableView? {
            if let t = v as? NSTableView,
               t.tableColumns.contains(where: { $0.identifier.rawValue == "kids" }) { return t }
            for s in v.subviews { if let f = walk(s) { return f } }
            return nil
        }
        let t = try XCTUnwrap(win.contentView.flatMap(walk))
        let col = try XCTUnwrap(t.tableColumns.first { $0.identifier.rawValue == "kids" })
        let cellView = try XCTUnwrap(vc.tableView(t, viewFor: col, row: 0))
        func label(_ v: NSView) -> NSTextField? {
            if let f = v as? NSTextField { return f }
            for s in v.subviews { if let f = label(s) { return f } }
            return nil
        }
        XCTAssertEqual(label(cellView)?.stringValue, "—",
            "атрибуция потомков — GUI-механика, у CLI колонка остаётся «—»")
    }
}
