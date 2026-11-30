import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

extension NSView {
    /// поиск по identifier во всём поддереве (тесты не должны зависеть от
    /// порядка subviews)
    func descendantMarked(_ id: String) -> NSView? {
        if identifier?.rawValue == id { return self }
        for s in subviews { if let f = s.descendantMarked(id) { return f } }
        return nil
    }
}

/// UX-мелочь хостки 30.11: при длинном статусе кнопки «прилипали к краю»
/// вместо того, чтобы текст раньше уходил в «…». Проверка на МИНИМАЛЬНОМ
/// окне (560pt) с наихудшим длинным статусом: правые контролы держат
/// отступ 12pt, статус обрезается, соседей не трогает.
final class NarrowWindowTests: XCTestCase {
    override class func setUp() {
        TestSandbox.isolate()
        TestSandbox.resetStore()
    }

    func testLongStatusTruncatesInsteadOfShovingButtons() {
        _ = NSApplication.shared
        let vc = MainViewController()
        let win = NSWindow(contentViewController: vc)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 560, height: 440))   // minSize приложения
        win.contentView?.layoutSubtreeIfNeeded()

        // худший случай: статус длиннее всей строки — ставим прямо в лейбл
        guard let status = win.contentView?.descendantMarked("status") as? NSTextField
        else { return XCTFail("статус-лейбл (id=status) не найден") }
        status.stringValue = "2/2 серверов live · 3/3 приложений в туннеле · tun ✓ · "
            + "остальное через туннель · демон не успевает отвечать"
        _ = vc   // держать VC живым
        win.contentView?.layoutSubtreeIfNeeded()
        win.contentView?.superview?.layoutSubtreeIfNeeded()   // NSThemeFrame целиком
        win.contentView?.layoutSubtreeIfNeeded()
        defer { win.close() }

        guard let content = win.contentView else { return XCTFail("нет контента") }
        let rightLimit = content.bounds.maxX - 11   // 12pt отступ с запасом на rounding
        var offenders = [String]()
        var statusMaxX: CGFloat = -1
        func walk(_ v: NSView) {
            guard !v.isHidden, !v.frame.isEmpty else { return }
            let r = v.convert(v.bounds, to: content)
            if v is NSButton, r.maxX > rightLimit {
                let t = (v as? NSButton)?.title ?? "?"
                offenders.append("кнопка «\(t)» прилипла: maxX=\(r.maxX) > \(rightLimit)")
            }
            if v === status { statusMaxX = r.maxX }
            v.subviews.forEach(walk)
        }
        walk(content)
        XCTAssertGreaterThanOrEqual(statusMaxX, 0, "статус-лейбл не найден в обходе")
        XCTAssertLessThanOrEqual(statusMaxX, rightLimit,
                                 "статус не обрезался, а вылез за край: maxX=\(statusMaxX)")
        XCTAssertTrue(offenders.isEmpty, offenders.joined(separator: "\n"))
    }
}
