import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-4 (живой ревью 01.12): диалог «Новый список» нежизнеспособен — «Отмена»
/// не принимает клики, «Сохранить» лежит под наслоившимися слоями, заголовки
/// полезли друг на друга, контента не хватает по высоте. Класс причины —
/// programmatic-view с включённым translatesAutoresizingMaskIntoConstraints
/// (routeRow): AppKit добавляет ему автоконстрейнты от frame, конфликт
/// resolution сбрасывает звенья вертикальной цепочки. Инварианты геометрии
/// (тот же подход, что WindowGeometryTests — офф-скрин, без WindowServer).
final class ListEditorLayoutTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    /// isDescendant(of:) есть в UIKit, в AppKit — руками по superview
    private func isSelfOrDescendant(_ v: NSView?, of ancestor: NSView) -> Bool {
        var cur = v
        while let c = cur { if c === ancestor { return true }; cur = c.superview }
        return false
    }

    private func buildEditor(initial: AddressRule? = nil) -> ListEditor {
        _ = NSApplication.shared   // NSView/NSWindow требуют существующего NSApp
        let servers = [ServerSpec(id: "srv-1", name: "офис", confText: "x", enabled: true),
                       ServerSpec(id: "srv-2", name: "дом", confText: "y", enabled: false)]
        let e = ListEditor()
        e.build(initial: initial, servers: servers)
        e.window.contentView?.layoutSubtreeIfNeeded()
        return e
    }

    /// Вью диалога без идентификаторов — берём по типу и порядку addSubview
    /// (build раскладывает их детерминированно: имя, заголовок доменов,
    /// скролл доменов, заголовок CIDR, скролл CIDR, routeRow, кнопки).
    private struct Dialog {
        let content: NSView
        let name: NSTextField
        let dTitle: NSTextField
        let dScroll: NSScrollView
        let cTitle: NSTextField
        let cScroll: NSScrollView
        let routeRow: NSStackView
        let buttons: NSStackView
        let cancel: NSButton
        let ok: NSButton
        var topDownRows: [NSView] { [name, dTitle, dScroll, cTitle, cScroll, routeRow, buttons] }
    }

    private func dialog(_ e: ListEditor) -> Dialog {
        let content = e.window.contentView!
        let fields = content.subviews.compactMap { $0 as? NSTextField }
        let scrolls = content.subviews.compactMap { $0 as? NSScrollView }
        let stacks = content.subviews.compactMap { $0 as? NSStackView }
        XCTAssertEqual(fields.count, 3, "поля имени + два заголовка — прямые дети content")
        XCTAssertEqual(scrolls.count, 2, "два текстовых скролла — прямые дети content")
        XCTAssertEqual(stacks.count, 2, "routeRow и кнопки — прямые дети content")
        let btns = stacks[1].subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(btns.count, 2, "в ряду кнопок ровно две кнопки")
        return Dialog(content: content,
                      name: fields[0], dTitle: fields[1],
                      dScroll: scrolls[0], cTitle: fields[2], cScroll: scrolls[1],
                      routeRow: stacks[0], buttons: stacks[1],
                      cancel: btns.first { $0.title == "Отмена" }!,
                      ok: btns.first { $0.title == "Сохранить" }!)
    }

    /// Сердце LR-4: любой прямой ребёнок content участвует в Auto Layout —
    /// mask должен быть выключен. Один пропущенный флаг роняет всю цепочку.
    func testAllLayoutParticipantsOptOutOfAutoresizingMask() {
        let e = buildEditor()
        for v in e.window.contentView!.subviews {
            XCTAssertFalse(v.translatesAutoresizingMaskIntoConstraints,
                "\(type(of: v)) легитимен в Auto Layout с включённой autoresizing-маской — "
                + "это конфликт, который снёс диалог (LR-4)")
        }
    }

    /// Строки идут сверху вниз без наслоений, ничего не вылезает за content
    /// (окно фиксированной высоты: при нехватке AppKit рвёт нижний пин и
    /// кнопки уходят за нижний край — «не кликабельная Отмена» из скрина).
    func testVerticalChainNoOverlapAndNothingClipped() {
        let d = dialog(buildEditor())
        let h = d.content.bounds.height
        for row in d.topDownRows {
            XCTAssertGreaterThan(row.frame.width, 0, "\(type(of: row)) схлопнут по ширине")
            XCTAssertGreaterThan(row.frame.height, 0, "\(type(of: row)) схлопнут по высоте")
            XCTAssertGreaterThanOrEqual(row.frame.minY, 0, "\(type(of: row)) вылез за нижний край")
            XCTAssertLessThanOrEqual(row.frame.maxY, h + 0.5, "\(type(of: row)) вылез за верхний край")
        }
        // content не flipped: y растёт вверх, «выше» = больший minY
        for i in 0..<(d.topDownRows.count - 1) {
            let above = d.topDownRows[i], below = d.topDownRows[i + 1]
            XCTAssertGreaterThanOrEqual(above.frame.minY, below.frame.maxY - 0.5,
                "строки \(i) и \(i + 1) наслоились по вертикали")
        }
    }

    /// Клики доходят до кнопок: ни одна вьюха не лежит поверх них (LR-4 —
    /// «Отмена не нажимается», «Сохранить» под слоем).
    func testDialogButtonsAcceptClicks() {
        let d = dialog(buildEditor())
        for btn in [d.cancel, d.ok] as [NSButton] {
            let center = d.content.convert(
                NSPoint(x: btn.bounds.midX, y: btn.bounds.midY), from: btn)
            let hit = d.content.hitTest(center)
            XCTAssertTrue(isSelfOrDescendant(hit, of: btn),
                "клик по «\(btn.title)» перехватывает \(hit.map { String(describing: type(of: $0)) } ?? "ничего")")
        }
    }

    /// Честная сводка бывает длинной (дубли/битые строки) — обёртка не должна
    /// выталкивать кнопки/контент за окно: высота обязана подстраховываться.
    func testLongHonestNoteStillKeepsEverythingInside() {
        let messy = AddressRule(name: "мусор", domains: ["dup.com", "dup.com", "dup.com",
                                                         "", "  ", "ok.com"],
                                cidrs: ["не-cidr", "300.1.1.0/24", "203.0.113.0/24"])
        let e = buildEditor(initial: messy)
        let d = dialog(e)
        XCTAssertTrue(d.buttons.subviews.contains { $0 is NSTextField },
                      "честная сводка должна жить в ряду кнопок")
        let h = d.content.bounds.height
        XCTAssertGreaterThanOrEqual(d.buttons.frame.minY, 0,
            "длинная сводка вытолкнула кнопки за нижний край окна")
        XCTAssertLessThanOrEqual(d.buttons.frame.maxY, h)
        XCTAssertGreaterThanOrEqual(d.name.frame.maxY, 0)
    }

    /// Честность кнопки закреплена явно: пустой список матчил бы весь трафик —
    /// «Сохранить» disabled; первая живая строка включает.
    func testSaveEnabledOnlyWhenNonEmpty() {
        let e = buildEditor()
        let d = dialog(e)
        XCTAssertFalse(d.ok.isEnabled, "пустой список нельзя сохранить")
        XCTAssertTrue(d.cancel.isEnabled)
        (d.dScroll.documentView as? NSTextView)?.string = "example.com"
        e.textDidChange(Notification(name: .init("test")))
        XCTAssertTrue(d.ok.isEnabled)
    }
}
