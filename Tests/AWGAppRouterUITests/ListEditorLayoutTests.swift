import AppKit
import XCTest
import AWGAppRouterKit
@testable import AWGAppRouterUI

/// LR-4 (живой ревью 01.12): диалог «Новый список» нежизнеспособен — «Отмена»
/// не принимает клики, «Сохранить» лежит под наслоившимися слоями, заголовки
/// полезли друг на друга, контента не хватает по высоте. Класс причины —
/// programmatic-view с включённым translatesAutoresizingMaskIntoConstraints:
/// AppKit добавляет автоконстрейнты от frame, конфликт resolution сбрасывает
/// звенья вертикальной цепочки. Инварианты геометрии (тот же подход, что
/// WindowGeometryTests — офф-скрин, без WindowServer).
/// Идентичность вью — по identifier (пре-релизное ревью прогона №3: порядок subviews как
/// источник истины даёт false green и trap при перестановке).
final class ListEditorLayoutTests: XCTestCase {
    override class func setUp() { TestSandbox.isolate() }

    /// tolerance метрик шрифтов — на другой macOS строки гуляют на ~1pt;
    /// берём допуск WindowGeometryTests (accuracy 1.5)
    private let eps: CGFloat = 1.5

    private func buildEditor(initial: AddressRule? = nil) throws -> ListEditor {
        _ = NSApplication.shared   // NSView/NSWindow требуют существующего NSApp
        let servers = [ServerSpec(id: "srv-1", name: "офис", confText: "x", enabled: true),
                       ServerSpec(id: "srv-2", name: "дом", confText: "y", enabled: false)]
        let e = ListEditor()
        e.build(initial: initial, servers: servers)
        e.window.contentView?.layoutSubtreeIfNeeded()
        return e
    }

    private struct Dialog {
        let content: NSView
        let name: NSTextField
        let dTitle: NSTextField
        let dScroll: NSScrollView
        let cTitle: NSTextField
        let cScroll: NSScrollView
        let routeRow: NSStackView
        let summary: NSTextField
        let buttons: NSStackView
        let cancel: NSButton
        let ok: NSButton
        var topDownRows: [NSView] { [name, dTitle, dScroll, cTitle, cScroll, routeRow, buttons] }
        /// сводка — прямой ребёнок content после GREEN; convert оставлен,
        /// чтобы тест не зависел от того, где она живёт structurally
        var summaryInContent: NSRect { content.convert(summary.frame, from: summary.superview!) }
    }

    private func dialog(_ e: ListEditor) throws -> Dialog {
        let content = try XCTUnwrap(e.window.contentView)
        func view(_ id: String, _ t: String) throws -> NSView {
            try XCTUnwrap(content.descendantMarked(id), "диалог не размечен identifier «\(id)» (\(t))")
        }
        return Dialog(
            content: content,
            name: try XCTUnwrap(view("le-name", "поле имени") as? NSTextField),
            dTitle: try XCTUnwrap(view("le-dtitle", "заголовок доменов") as? NSTextField),
            dScroll: try XCTUnwrap(view("le-dscroll", "скролл доменов") as? NSScrollView),
            cTitle: try XCTUnwrap(view("le-ctitle", "заголовок CIDR") as? NSTextField),
            cScroll: try XCTUnwrap(view("le-cscroll", "скролл CIDR") as? NSScrollView),
            routeRow: try XCTUnwrap(view("le-route", "ряд «Куда»") as? NSStackView),
            summary: try XCTUnwrap(view("le-summary", "честная сводка") as? NSTextField),
            buttons: try XCTUnwrap(view("le-buttons", "ряд кнопок") as? NSStackView),
            cancel: try XCTUnwrap(view("le-cancel", "Отмена") as? NSButton),
            ok: try XCTUnwrap(view("le-ok", "Сохранить") as? NSButton))
    }

    /// Сердце LR-4: любой прямой ребёнок content участвует в Auto Layout —
    /// mask должен быть выключен. Один пропущенный флаг роняет всю цепочку.
    func testAllLayoutParticipantsOptOutOfAutoresizingMask() throws {
        let d = try dialog(buildEditor())
        for v in d.content.subviews {
            XCTAssertFalse(v.translatesAutoresizingMaskIntoConstraints,
                "\(type(of: v)) легитимен в Auto Layout с включённой autoresizing-маской — "
                + "это конфликт, который снёс диалог (LR-4)")
        }
    }

    /// Строки идут сверху вниз без наслоений, ничего не вылезает за content.
    func testVerticalChainNoOverlapAndNothingClipped() throws {
        let d = try dialog(buildEditor())
        let h = d.content.bounds.height
        for row in d.topDownRows {
            XCTAssertGreaterThan(row.frame.width, 0, "\(type(of: row)) схлопнут по ширине")
            XCTAssertGreaterThan(row.frame.height, 0, "\(type(of: row)) схлопнут по высоте")
            XCTAssertGreaterThanOrEqual(row.frame.minY, -eps, "\(type(of: row)) вылез за нижний край")
            XCTAssertLessThanOrEqual(row.frame.maxY, h + eps, "\(type(of: row)) вылез за верхний край")
        }
        // content не flipped: y растёт вверх, «выше» = больший minY
        for i in 0..<(d.topDownRows.count - 1) {
            let above = d.topDownRows[i], below = d.topDownRows[i + 1]
            XCTAssertGreaterThanOrEqual(above.frame.minY, below.frame.maxY - eps,
                "строки \(i) и \(i + 1) наслоились по вертикали")
        }
        // нижний.margin жив: ряд кнопок не впритык к краю («не кликабельная
        // Отмена» из LR-4 начиналась с потерянного нижнего пина)
        XCTAssertGreaterThanOrEqual(d.buttons.frame.minY, 16 - eps)
    }

    /// Клики доходят до кнопок: ни одна вьюха не лежит поверх них.
    func testDialogButtonsAcceptClicks() throws {
        let d = try dialog(buildEditor())
        for btn in [d.cancel, d.ok] as [NSButton] {
            let center = d.content.convert(
                NSPoint(x: btn.bounds.midX, y: btn.bounds.midY), from: btn)
            let hit = d.content.hitTest(center)
            XCTAssertTrue(isSelfOrDescendant(hit, of: btn),
                "клик по «\(btn.title)» перехватывает \(hit.map { String(describing: type(of: $0)) } ?? "ничего")")
        }
    }

    /// Механизм «высота следует за сводкой» — напрямую (шов internal, как
    /// build). Ревет на текущем коде: без preferredMaxLayoutWidth сводка в
    /// измерении всегда 1 строка, delta=0 — слежение было no-op (пре-релизное
    /// ревью прогона №1: fittingSize в вакууме ширины не видит wrap'а). И обратно:
    /// окно обязано не только расти, но и сжиматься (иначе дрейф под Dock).
    func testSizeToFitTracksSummaryLabelHeight() throws {
        let e = try buildEditor()
        let d = try dialog(e)
        let h0 = d.content.bounds.height
        d.summary.stringValue = String(repeating: "длинная честная сводка ", count: 12)
        e.sizeWindowToFittingContent()
        d.content.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(d.summary.frame.height, 20,
            "сводка на всю ширину из ~250 символов обязана стать многострочной")
        XCTAssertGreaterThan(d.content.bounds.height, h0 + 8,
            "окно не последовало за выросшей сводкой (no-op слежение)")
        XCTAssertGreaterThanOrEqual(d.buttons.frame.minY, 16 - eps,
            "рост сводки съел нижний margin — путь к кнопкам за краем (LR-4)")
        XCTAssertLessThanOrEqual(d.summaryInContent.maxY, d.routeRow.frame.minY + eps,
            "разросшаяся сводка наслоилась на ряд «Куда»")
        d.summary.stringValue = ""
        e.sizeWindowToFittingContent()
        d.content.layoutSubtreeIfNeeded()
        XCTAssertEqual(d.content.bounds.height, h0, accuracy: eps,
            "окно не сжалось после уборки сводки")
    }

    /// Живая паста мусора: цепочка обязана остаться непротиворечивой при
    /// ЛЮБОЙ длине сводки — нижний margin живёт, слои не наслоились.
    func testPasteHonestNoteKeepsChainIntact() throws {
        let messy = AddressRule(name: "мусор", domains: (1...80).map { _ in "dup.com" },
                                cidrs: (1...80).map { "битый\($0)" })
        let d = try dialog(buildEditor(initial: messy))
        XCTAssertFalse(d.summary.stringValue.isEmpty, "на мусоре сводка обязана быть")
        XCTAssertGreaterThanOrEqual(d.buttons.frame.minY, 16 - eps)
        XCTAssertLessThanOrEqual(d.summaryInContent.maxY, d.routeRow.frame.minY + eps,
            "сводка наслоилась на ряд «Куда»")
        XCTAssertGreaterThanOrEqual(d.summaryInContent.minY, d.buttons.frame.maxY - eps,
            "сводка наслоилась на ряд кнопок или провалилась под него")
        XCTAssertGreaterThanOrEqual(d.buttons.frame.minY, 0, "кнопки за нижним краем окна")
        XCTAssertLessThanOrEqual(d.name.frame.maxY, d.content.bounds.height + eps)
    }

    /// Честность кнопки закреплена явно: пустой список матчил бы весь трафик —
    /// «Сохранить» disabled; первая живая строка включает.
    func testSaveEnabledOnlyWhenNonEmpty() throws {
        let e = try buildEditor()
        let d = try dialog(e)
        XCTAssertFalse(d.ok.isEnabled, "пустой список нельзя сохранить")
        XCTAssertTrue(d.cancel.isEnabled)
        (d.dScroll.documentView as? NSTextView)?.string = "example.com"
        e.textDidChange(Notification(name: .init("test")))
        XCTAssertTrue(d.ok.isEnabled)
    }

    /// Клики достают до текстовых полей (геометрическая часть LR-8): documentView
    /// не вырожден, лежит под кликом, готов принять first responder. Путь hitTest
    /// — ТОЛЬКО от корня content: hitTest у NSScrollView напрямую — невалидный
    /// вызов (возвращает nil и на живом tv, ложная тревога в первом зонде).
    func testTextAreasAreReachableAndFocusable() throws {
        let e = try buildEditor()
        let d = try dialog(e)
        for (name, scroll) in [("Домены", d.dScroll), ("CIDR", d.cScroll)] {
            let tv = try XCTUnwrap(scroll.documentView as? NSTextView,
                                   "\(name): documentView не NSTextView")
            XCTAssertGreaterThan(tv.frame.width, 1, "\(name): documentView схлопнут по ширине")
            XCTAssertGreaterThan(tv.frame.height, 1, "\(name): documentView схлопнут по высоте")
            XCTAssertGreaterThanOrEqual(tv.frame.width, scroll.contentView.bounds.width - eps,
                "\(name): documentView шире/уже clip'а — текст не там, где поле")
            let p = d.content.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY),
                                      from: scroll)
            let hit = d.content.hitTest(p)
            XCTAssertTrue(isSelfOrDescendant(hit, of: tv),
                "\(name): клик по центру поля ловит \(hit.map { String(describing: type(of: $0)) } ?? "ничего"), а не текстовый view")
            XCTAssertTrue(e.window.makeFirstResponder(tv),
                "\(name): NSTextView не принимаетFirstResponder")
            XCTAssertTrue(e.window.firstResponder === tv,
                "\(name): после makeFirstResponder фокус не на текстовом view")
        }
    }

    /// Живой путь LR-8 покрыт НЕ здесь, а spike/ui-probe (scripts/ui-probe.sh):
    /// NSTextView.mouseDown внутри запускает трекинг мыши (nextEvent(matching:))
    /// и в синхронном XCTest-инжекте без ранлупа зависает до таймаута AppKit —
    /// «зелёный» sendEvent-тест тут физически не может быть честным.
    /// Здесь — структурный контракт, который этот ранлуп обязан использовать:
    /// все текстовые поля диалога принимают первый клик (acceptsFirstMouse=true)
    /// и при клике в неключевое окно сами берут Key/Active (FirstMouseControls).
    func testTextFieldsAcceptFirstMouse() throws {
        let d = try dialog(buildEditor())
        let dom = try XCTUnwrap(d.dScroll.documentView)
        let cidr = try XCTUnwrap(d.cScroll.documentView)
        for (name, v) in [("Домены", dom), ("CIDR", cidr)] {
            XCTAssertTrue(v.acceptsFirstMouse(for: nil),
                "\(name): NSTextView по умолчанию игнорирует первый клик в неактивном окне — диалог обязан использовать FirstMouseTextView")
            XCTAssertTrue(v is FirstMouseTextView,
                "\(name): ожидается FirstMouseTextView, got \(type(of: v))")
        }
        let name = try XCTUnwrap(d.content.descendantMarked("le-name") as? NSTextField)
        XCTAssertTrue(name.acceptsFirstMouse(for: nil),
            "поле имени обязано принимать первый клик (FirstMouseTextField)")
        XCTAssertTrue(name is FirstMouseTextField, "ожидается FirstMouseTextField, got \(type(of: name))")
    }

    /// LR-15 (живой журнал 1.1.6 с машины пользователя): КАЖДЫЙ клик в бокс
    /// «Домены»/«IP» приземлялся в hit=_NSClipViewOverhangView. Причина:
    /// isVerticallyResizable NSTextView в NSScrollView занимает только высоту
    /// текста (пустое поле ≈ строка ~20pt), остальная видимая площадь коробки
    /// — кайма clip view, клик туда не достигает поля. Живой tiling так делает
    /// ВСЕГДА, а статичный XCTest этого не видел (tv ещё не сжимался) — hence
    /// контракт на уровне hook'а, который live-тайлинг обязан использовать:
    /// clip view обязан отдавать documentView высоту не меньше видимой области.
    func testTextFieldsFillTheirBoxes() throws {
        let d = try dialog(buildEditor())
        for (name, scroll) in [("Домены", d.dScroll), ("IP", d.cScroll)] {
            XCTAssertTrue(scroll is FillTextScroll,
                "\(name): ожидается FillTextScroll, got \(type(of: scroll))")
            let clip = scroll.contentView
            XCTAssertGreaterThan(clip.bounds.height, 40,
                "\(name): clip не залейоутен — тест слепой")
            let tv = try XCTUnwrap(scroll.documentView as? NSTextView)
            // live-сжатие текстовой системой (пустой текст → одна строка);
            // статичный XCTest его не дожидается, поэтому воспроизводим сами
            tv.frame.size.height = 20
            scroll.tile()   // ровно то, что AppKit вызывает при live-тайлинге
            XCTAssertGreaterThanOrEqual(tv.frame.height, clip.bounds.height - eps,
                "\(name): после тайлинга documentView обязан занять всю видимую высоту — иначе клик в пустой части бокса ловит оверханг (live-журнал: hit=_NSClipViewOverhangView)")
            XCTAssertGreaterThanOrEqual(tv.minSize.height, clip.bounds.height - eps,
                "\(name): minSize не защищён — текстовая система сожмёт поле обратно при первой перерисовке")
        }
    }

    /// LR-15b (живой live-иерархия 1.1.8, снята lldb с процесса пользователя):
    /// FirstMouseTextView f=(0,0,0,168) при clip 421×168 — по высоте наш tile
    /// защитил, но ширина сжала в 0: пустой текст → sizeToFit подгоняет ШИРИНУ
    /// под содержимое (пустое ⇒ 0), minSize.width никто не выставлял. Оверханг
    /// (0,0,421,168) закрыл весь бокс — «поля не кликабельны» вернулись теми
    /// же скринами. Контракт: tile обязан гарантировать обеим осям documentView
    /// размеры не меньше видимой области clip (текстовые поля у нас без
    /// горизонтального скролла — ширина вью == ширина вьюпорта).
    func testTextFieldsFillWidthToo() throws {
        let d = try dialog(buildEditor())
        for (name, scroll) in [("Домены", d.dScroll), ("IP", d.cScroll)] {
            let clip = scroll.contentView
            let tv = try XCTUnwrap(scroll.documentView as? NSTextView)
            XCTAssertGreaterThan(clip.bounds.width, 40, "\(name): clip не залейоутен")
            // live-сжатие ширины текстовой системой (пустой текст) —
            // воспроизводим сами, статичный XCTest его не дождётся
            tv.frame.size.width = 0
            tv.minSize.width = 0
            scroll.tile()
            XCTAssertGreaterThanOrEqual(tv.frame.width, clip.bounds.width - eps,
                "\(name): после тайлинга documentView обязан занять всю ширину — пустой sizeToFit сжимает её в 0 и оверханг съедает бокс (live 1.1.8: f=(0,0,0,168))")
            XCTAssertGreaterThanOrEqual(tv.minSize.width, clip.bounds.width - eps,
                "\(name): minSize.width не защищён — поле сожмётся при первой перерисовке")
        }
    }

    /// LR-17 (живой отзыв на 1.1.9: «шрифт мелкий, текст прилип к верхнему
    /// краю»): боксы адресов наборот 11pt и без верхнего отступа — после
    /// клика каретка сидит вплотную к рамке. Контракт читаемости: моноширный
    /// не мельче 12pt и textContainerInset.height >= 4 (symmetric inset —
    /// нижний край получает столько же, это хорошо для многострочных боксов).
    func testAddressBoxesReadableFontAndTopInset() throws {
        let d = try dialog(buildEditor())
        for (name, scroll) in [("Домены", d.dScroll), ("IP", d.cScroll)] {
            let tv = try XCTUnwrap(scroll.documentView as? NSTextView)
            let size = tv.font?.pointSize ?? 0
            XCTAssertGreaterThanOrEqual(size, 12,
                "\(name): шрифт \(size)pt мельче 12pt — пользователь просил крупнее (12–14)")
            XCTAssertNotNil(tv.font, "\(name): шрифт не выставлен")
            XCTAssertTrue(tv.font!.isFixedPitch,
                "\(name): списки адресов обязаны быть моноширинными (выровненные колонки)")
            XCTAssertGreaterThanOrEqual(tv.textContainerInset.height, 4,
                "\(name): текст прилип к верхнему краю поля — нужен отступ ~4pt")
        }
    }

    /// LR-9 (тот же скрин): у СОВЕРШЕННО пустого редактора сводка не должна
    /// врать «не уедут в ядро: 1 домен(ов)» — одна пустая строка в пустом
    /// поле это не «мусор», это ничего.
    func testEmptyEditorKeepsSummaryQuiet() throws {
        let d = try dialog(buildEditor())
        XCTAssertEqual(d.summary.stringValue, "пуст",
            "пустой редактор обязан показывать только «пуст», без предупреждений")
        XCTAssertFalse(d.summary.stringValue.contains("⚠"),
            "пустой редактор не должен объявлять дропнутые строки: \(d.summary.stringValue)")
    }

    /// LR-12 (живой ревью 1.1.4: «Tab не переходит между полями»). Tab из
    /// многострочного NSTextView по умолчанию ВСТАВЛЯЕТ табуляцию, а не ведёт
    /// фокус; и key view loop в программном UI без nextKeyView пуст. Диалог
    /// обязан: Tab/D-Tab ходят по цепочке имя→домены→ip. Путь insertTab —
    /// ровно то, что вызывает field editor по Tab; sendEvent здесь не нужен
    /// (он врал — см. урок LR-13), живой ранлуп подтверждает spike/ui-probe.
    func testTabMovesFocusThroughChain() throws {
        let e = try buildEditor()
        let d = try dialog(e)
        let win = try XCTUnwrap(e.window)
        win.makeKeyAndOrderFront(nil)
        defer { win.orderOut(nil) }
        let dom = try XCTUnwrap(d.dScroll.documentView as? NSTextView)
        let cidr = try XCTUnwrap(d.cScroll.documentView as? NSTextView)

        win.makeFirstResponder(dom)
        dom.insertTab(nil)
        let afterTab = try XCTUnwrap(win.firstResponder as? NSTextView)
        XCTAssertTrue(afterTab === cidr,
            "Tab из «Домены» обязан перевести фокус на «IP», остался \(type(of: afterTab))")
        afterTab.insertBacktab(nil)
        let afterShift = try XCTUnwrap(win.firstResponder as? NSTextView)
        XCTAssertTrue(afterShift === dom,
            "Shift-Tab из «IP» обязан вернуть фокус на «Домены»")
    }

    /// isDescendant(of:) есть в UIKit, в AppKit — руками по superview
    private func isSelfOrDescendant(_ v: NSView?, of ancestor: NSView) -> Bool {
        var cur = v
        while let c = cur { if c === ancestor { return true }; cur = c.superview }
        return false
    }
}
