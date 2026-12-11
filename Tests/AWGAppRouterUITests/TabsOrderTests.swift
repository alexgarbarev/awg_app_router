import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-22 (живое UX-замечание): порядок вкладок «Приложения · Списки · Туннели»
/// — рабочие сущности первыми, редкое управление серверами последним.
final class TabsOrderTests: XCTestCase {
    override class func setUp() {
        TestSandbox.isolate()
        TestSandbox.resetStore()
    }

    private func makeWindow() -> (NSWindow, MainViewController) {
        _ = NSApplication.shared
        let vc = MainViewController()
        let win = NSWindow(contentViewController: vc)
        win.setContentSize(NSSize(width: 640, height: 520))
        return (win, vc)
    }

    func testTabOrderServersLast() throws {
        let (win, _) = makeWindow()
        guard let seg = win.contentView.flatMap({ findSegment($0) }) else {
            return XCTFail("сегмент вкладок не найден")
        }
        let labels = (0..<seg.segmentCount).map { seg.label(forSegment: $0) ?? "?" }
        XCTAssertEqual(labels, ["Приложения", "Списки", "Туннели"],
            "порядок вкладок: списки — рабочая вкладка, серверы (редкое управление) последними")
    }

    func testSelectingLastSegmentShowsServersNotLists() throws {
        let (win, _) = makeWindow()
        guard let seg = win.contentView.flatMap({ findSegment($0) }),
              let target = seg.target, let action = seg.action else {
            return XCTFail("сегмент вкладок не найден или без действия")
        }
        seg.selectedSegment = 2
        target.perform(action)
        win.contentView?.layoutSubtreeIfNeeded()
        let serversVisible = try visibleTable(withColumn: "endpoint", in: win)
        XCTAssertNotNil(serversVisible, "на последнем сегменте обязана быть таблица серверов (колонка endpoint)")
        let listsVisible = try visibleTable(withColumn: "lroute", in: win)
        XCTAssertNil(listsVisible, "таблица списков на сегменте «Туннели» обязана быть скрыта")
    }

    private func findSegment(_ v: NSView) -> NSSegmentedControl? {
        if let s = v as? NSSegmentedControl { return s }
        for sub in v.subviews { if let s = findSegment(sub) { return s } }
        return nil
    }

    /// таблица с данной колонкой, видимая от корня (все предки не isHidden)
    private func visibleTable(withColumn id: String, in win: NSWindow) throws -> NSTableView? {
        func visible(_ v: NSView, through root: NSView) -> Bool {
            var cur: NSView? = v
            while let c = cur {
                if c.isHidden { return false }
                if c === root { return true }
                cur = c.superview
            }
            return false
        }
        func walk(_ v: NSView) -> NSTableView? {
            if let t = v as? NSTableView,
               t.tableColumns.contains(where: { $0.identifier.rawValue == id }) { return t }
            for s in v.subviews { if let f = walk(s) { return f } }
            return nil
        }
        guard let root = win.contentView else { return nil }
        guard let t = walk(root) else { return nil }
        return visible(t, through: root) ? t : nil
    }
}

